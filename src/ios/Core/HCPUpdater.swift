import CryptoKit
import Foundation

/// A complete release on disk: the bundled www or a downloaded release folder.
public struct HCPRelease {
	public let root: URL
	public let config: HCPApplicationConfig
	public let manifest: HCPManifest

	public init(root: URL) throws {
		self.root = root
		config = try HCPApplicationConfig(data: Data(contentsOf: root.appendingPathComponent("chcp.json")))
		manifest = try HCPManifest(data: Data(contentsOf: root.appendingPathComponent("chcp.manifest")))
	}
}

public struct HCPVersionInfo: Equatable {
	public let currentWebVersion: String
	public let readyToInstallWebVersion: String?
	public let appVersion: String
	public let buildVersion: String
}

/// Downloads and installs releases. One operation at a time; `installUpdate` while a download runs is refused.
public actor HCPUpdater {
	public typealias Log = @Sendable (String) -> Void

	private let storage: HCPStorage
	private let bundle: HCPRelease
	private let native: HCPNativeVersion
	private let http: HCPHTTPClient
	private let configURL: URL
	private let serving: HCPServingState
	private let log: Log
	private let parallelDownloads: Int
	private let startPage: String
	/// Debug builds only (fake update server); release builds require https for the config and the content.
	private let allowInsecureHTTP: Bool

	public private(set) var state: HCPState
	private var fetching = false

	public init(storage: HCPStorage, bundle: HCPRelease, native: HCPNativeVersion, state: HCPState, http: HCPHTTPClient, configURL: URL, serving: HCPServingState, startPage: String = "index.html", allowInsecureHTTP: Bool = false, parallelDownloads: Int = 4, log: @escaping Log = { _ in }) {
		self.startPage = startPage
		self.allowInsecureHTTP = allowInsecureHTTP
		self.storage = storage
		self.bundle = bundle
		self.native = native
		self.state = state
		self.http = http
		self.configURL = configURL
		self.serving = serving
		self.parallelDownloads = max(1, parallelDownloads)
		self.log = log
	}

	/// The release currently served.
	private func currentRelease() throws -> HCPRelease {
		guard let active = state.active else { return bundle }
		return try HCPRelease(root: storage.releaseURL(active))
	}

	private func save(_ newState: HCPState) throws {
		try storage.saveState(newState)
		state = newState
	}

	// MARK: Fetch

	public func fetchUpdate() async throws -> HCPApplicationConfig {
		guard !fetching else { throw HCPError.downloadAlreadyInProgress }
		fetching = true
		defer { fetching = false }

		// The hashes come over the same connection as the files: plain http would let the network replace the app's code
		guard allowInsecureHTTP || configURL.scheme == "https" else {
			throw HCPError.failedToDownloadApplicationConfig("\(configURL.absoluteString) isn't https")
		}
		let configData: Data
		do {
			configData = try await http.data(from: configURL)
		} catch {
			throw HCPError.failedToDownloadApplicationConfig(String(describing: error))
		}
		let newConfig = try HCPApplicationConfig(data: configData)
		guard allowInsecureHTTP || newConfig.contentURL.scheme == "https" else {
			throw HCPError.newApplicationConfigIsInvalid("content_url \(newConfig.contentURL.absoluteString) isn't https")
		}
		let current = try currentRelease()

		if newConfig.release == current.config.release {
			// The server is back on the served release: a downloaded release was withdrawn.
			if let pending = state.pending {
				var newState = state
				newState.pending = nil
				try save(newState)
				try? storage.moveToTrash(storage.releaseURL(pending))
				log("Dropped pending release \(pending), the server serves \(newConfig.release) again")
			}
			throw HCPError.nothingToUpdate
		}
		if newConfig.release == state.pending {
			throw HCPError.nothingToUpdate
		}

		let manifestData: Data
		do {
			manifestData = try await http.data(from: newConfig.url(forFile: "chcp.manifest"))
		} catch {
			throw HCPError.failedToDownloadContentManifest(String(describing: error))
		}
		let newManifest = try HCPManifest(data: manifestData)
		guard newManifest.files[startPage] != nil else {
			throw HCPError.updateIsInvalid("the release has no \(startPage)")
		}
		let diff = current.manifest.diff(to: newManifest)
		log("Release \(newConfig.release): \(diff.download.count) files to download, \(diff.copy.count) to copy")

		let staging: URL
		do {
			staging = try storage.prepareStaging(for: newConfig.release)
		} catch {
			throw HCPError.failedToCopyNewContentFiles(String(describing: error))
		}
		do {
			// Files that can't be copied intact (missing or changed in the current release) are downloaded instead
			let notCopied = await HCPUpdater.copyFiles(diff.copy, from: current.root, to: staging, manifest: newManifest, log: log)
			try await downloadFiles(diff.download + notCopied, config: newConfig, manifest: newManifest, to: staging)
			do {
				try newConfig.data.write(to: staging.appendingPathComponent("chcp.json"))
				try newManifest.data.write(to: staging.appendingPathComponent("chcp.manifest"))
				try storage.commit(staging: staging, release: newConfig.release, manifest: newManifest)
			} catch let error as HCPError {
				throw error
			} catch {
				throw HCPError.failedToCopyNewContentFiles(String(describing: error))
			}
		} catch {
			try? storage.moveToTrash(staging)
			throw error
		}

		let previousPending = state.pending
		var newState = state
		newState.pending = newConfig.release
		try save(newState)
		if let previousPending, previousPending != newConfig.release {
			try? storage.moveToTrash(storage.releaseURL(previousPending))
		}
		return newConfig
	}

	/// Copies and verifies unchanged files; returns the ones that couldn't be copied intact.
	/// Runs off the actor (slow file work must not block `isUpdateAvailableForInstallation` and `installUpdate`).
	/// `@concurrent`: with `NonisolatedNonsendingByDefault` (Swift 6.2) a plain `nonisolated async` would run on the actor.
	@concurrent private nonisolated static func copyFiles(_ files: [String], from source: URL, to destination: URL, manifest: HCPManifest, log: Log) async -> [String] {
		let fileManager = FileManager.default
		var failed: [String] = []
		for file in files {
			let target = destination.appendingPathComponent(file)
			do {
				try fileManager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
				try fileManager.copyItem(at: source.appendingPathComponent(file), to: target)
				guard try HCPUpdater.md5(of: target) == manifest.files[file] else {
					try fileManager.removeItem(at: target)
					failed.append(file)
					continue
				}
			} catch {
				try? fileManager.removeItem(at: target)
				failed.append(file)
			}
		}
		if !failed.isEmpty {
			log("\(failed.count) files couldn't be copied from the current release, downloading them")
		}
		return failed
	}

	private func downloadFiles(_ files: [String], config: HCPApplicationConfig, manifest: HCPManifest, to destination: URL) async throws {
		let http = self.http
		let limit = parallelDownloads
		try await withThrowingTaskGroup(of: Void.self) { group in
			var iterator = files.makeIterator()
			func addNext() {
				guard let file = iterator.next() else { return }
				let expected = manifest.files[file] ?? ""
				group.addTask {
					try await HCPUpdater.download(file: file, from: config.url(forFile: file), expectedHash: expected, into: destination, http: http)
				}
			}
			for _ in 0 ..< limit { addNext() }
			while try await group.next() != nil { addNext() }
		}
	}

	private static func download(file: String, from url: URL, expectedHash: String, into destination: URL, http: HCPHTTPClient) async throws {
		let target = destination.appendingPathComponent(file)
		do {
			try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
			try await http.download(from: url, to: target)
		} catch {
			throw HCPError.failedToDownloadUpdateFiles("\(file): \(error)")
		}
		let actual = try md5(of: target)
		guard actual == expectedHash else {
			throw HCPError.updateIsInvalid("hash mismatch for \(file)")
		}
	}

	static func md5(of url: URL) throws -> String {
		let handle = try FileHandle(forReadingFrom: url)
		defer { try? handle.close() }
		var hasher = Insecure.MD5()
		while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
			hasher.update(data: chunk)
		}
		return hasher.finalize().map { String(format: "%02x", $0) }.joined()
	}

	// MARK: Install

	public func isUpdateAvailableForInstallation() -> (readyToInstallVersion: String, currentVersion: String)? {
		guard let pending = state.pending, storage.isComplete(pending) else { return nil }
		return (pending, state.active ?? native.bundleRelease)
	}

	/// Switches to the pending release. The state is written before the caller reloads the page,
	/// so the reloaded page finds nothing to install (no install loop).
	@discardableResult
	public func installUpdate() throws -> String {
		guard !fetching else { throw HCPError.cantInstallWhileDownloadInProgress }
		guard let pending = state.pending, storage.isComplete(pending) else { throw HCPError.nothingToInstall }
		let release: HCPRelease
		do {
			release = try HCPRelease(root: storage.releaseURL(pending))
		} catch {
			throw HCPError.updateIsInvalid(String(describing: error))
		}

		let previous = state.active
		var newState = state
		newState.active = pending
		newState.pending = nil
		try save(newState)
		serving.update(HCPServingSnapshot(releaseURL: release.root, activeFiles: Set(release.manifest.files.keys), bundleFiles: Set(bundle.manifest.files.keys)))
		if let previous, previous != pending {
			try? storage.moveToTrash(storage.releaseURL(previous))
		}
		log("Installed release \(pending)")
		return pending
	}

	public func versionInfo() -> HCPVersionInfo {
		HCPVersionInfo(currentWebVersion: state.active ?? native.bundleRelease, readyToInstallWebVersion: state.pending, appVersion: native.appVersion, buildVersion: native.buildVersion)
	}

	// MARK: Startup helpers

	/// Deletes what failed downloads and installs left in the trash. Runs off the actor (`@concurrent`, see `copyFiles`).
	@concurrent public nonisolated func emptyTrash() async {
		storage.emptyTrash()
	}

	/// Background work after startup: delete leftovers, then (once) the 1.x plugin's files.
	/// Inside the actor only cheap renames into the trash (so a release can't become referenced while it's deleted);
	/// the deleting itself runs off the actor. A download that started first keeps its staging folder.
	public func cleanUp(legacy: @escaping @Sendable () -> Void) async throws {
		storage.trashUnreferenced(keeping: state.referencedReleases, includingStaging: !fetching)
		await emptyTrash()
		if !state.legacyCleanupDone {
			await Self.runOffActor(legacy)
			var newState = state
			newState.legacyCleanupDone = true
			try save(newState)
		}
	}

	@concurrent private nonisolated static func runOffActor(_ work: @Sendable () -> Void) async {
		work()
	}
}

/// Startup without awaiting anything (runs in `pluginInitialize`, before the start page loads).
public enum HCPStartup {
	public struct Result {
		public let state: HCPState
		public let serving: HCPServingSnapshot
		public let bundle: HCPRelease
		/// false: the state couldn't be read (e.g. before the first unlock). Serve the bundle and don't update or delete anything.
		public let storageAvailable: Bool
	}

	public static func run(storage: HCPStorage, bundle: HCPRelease, native: HCPNativeVersion) -> Result {
		let bundleFiles = Set(bundle.manifest.files.keys)
		let stored: HCPState?
		switch storage.readState() {
		case .missing: stored = nil
		case let .found(state): stored = state
		case .unreadable:
			return Result(state: HCPState(native: native), serving: .bundleOnly(bundleFiles: bundleFiles), bundle: bundle, storageAvailable: false)
		}
		var state = HCPState.atStartup(stored: stored, native: native, isComplete: storage.isComplete)
		var activeRelease: HCPRelease?
		if let active = state.active {
			activeRelease = try? HCPRelease(root: storage.releaseURL(active))
			if activeRelease == nil {
				state.active = nil
				state.pending = nil
			}
		}
		if state != stored {
			try? storage.saveState(state)
		}
		let serving = activeRelease.map { HCPServingSnapshot(releaseURL: $0.root, activeFiles: Set($0.manifest.files.keys), bundleFiles: bundleFiles) }
			?? .bundleOnly(bundleFiles: bundleFiles)
		return Result(state: state, serving: serving, bundle: bundle, storageAvailable: true)
	}
}
