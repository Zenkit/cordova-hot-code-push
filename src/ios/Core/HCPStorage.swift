import Foundation

/// Files on disk:
///
///     web-updates/
///       state.json
///       releases/<release>/   complete releases (with `.complete`)
///       staging/<release>/    being written, never served
///       trash/                deleted in the background
///
/// A release only appears under `releases/` after all its files are written and flushed (atomic rename).
/// State changes are written before anything is moved to the trash, so a crash never leaves the state pointing at a partial folder.
public final class HCPStorage: @unchecked Sendable {
	public static let completeMarker = ".complete"

	public let root: URL
	public var releasesURL: URL { root.appendingPathComponent("releases", isDirectory: true) }
	public var stagingURL: URL { root.appendingPathComponent("staging", isDirectory: true) }
	public var trashURL: URL { root.appendingPathComponent("trash", isDirectory: true) }
	public var stateURL: URL { root.appendingPathComponent("state.json") }

	private let fileManager = FileManager.default

	public init(root: URL) throws {
		self.root = root
		for url in [releasesURL, stagingURL, trashURL] {
			try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
		}
		#if os(iOS)
			var values = URLResourceValues()
			values.isExcludedFromBackup = true
			var mutableRoot = root
			try? mutableRoot.setResourceValues(values)
		#endif
	}

	// MARK: State

	public enum StoredState {
		case missing
		/// The file exists but can't be read right now (e.g. data protection before the first unlock). Nothing may be deleted.
		case unreadable
		/// Parsed state, nil when the file is corrupt.
		case found(HCPState?)
	}

	public func readState() -> StoredState {
		guard FileManager.default.fileExists(atPath: stateURL.path) else { return .missing }
		guard let data = try? Data(contentsOf: stateURL) else { return .unreadable }
		return .found(try? JSONDecoder().decode(HCPState.self, from: data))
	}

	public func loadState() -> HCPState? {
		if case let .found(state) = readState() { return state }
		return nil
	}

	/// temp file → flush → rename → flush the folder
	public func saveState(_ state: HCPState) throws {
		let encoder = JSONEncoder()
		encoder.outputFormatting = [.sortedKeys]
		let temp = root.appendingPathComponent("state.json.tmp")
		try encoder.encode(state).write(to: temp)
		try HCPFileSync.sync(temp, full: false)
		_ = try fileManager.replaceItemAt(stateURL, withItemAt: temp)
		try HCPFileSync.sync(root)
	}

	// MARK: Releases

	public func releaseURL(_ release: String) -> URL {
		releasesURL.appendingPathComponent(release, isDirectory: true)
	}

	public func isComplete(_ release: String) -> Bool {
		fileManager.fileExists(atPath: releaseURL(release).appendingPathComponent(HCPStorage.completeMarker).path)
	}

	/// A new, empty staging folder for one attempt to build a release (unique, so a late writer of an earlier attempt can't touch it).
	public func prepareStaging(for release: String) throws -> URL {
		let url = stagingURL.appendingPathComponent("\(release)-\(UUID().uuidString)", isDirectory: true)
		try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
		return url
	}

	/// Checks that every manifest file exists, flushes every file and folder of the staging release,
	/// writes the marker and moves it to `releases/`.
	public func commit(staging: URL, release: String, manifest: HCPManifest) throws {
		for file in manifest.files.keys where !fileManager.fileExists(atPath: staging.appendingPathComponent(file).path) {
			throw HCPError.failedToCopyNewContentFiles("\(file) is missing")
		}
		try HCPFileSync.syncTree(staging, full: false)
		let marker = staging.appendingPathComponent(HCPStorage.completeMarker)
		try Data().write(to: marker)
		try HCPFileSync.sync(marker, full: false)
		try HCPFileSync.sync(staging, full: false)

		let target = releaseURL(release)
		if fileManager.fileExists(atPath: target.path) {
			try moveToTrash(target)
		}
		try fileManager.moveItem(at: staging, to: target)
		// One full flush of the drive cache covers everything written before it
		try HCPFileSync.sync(releasesURL)
		try HCPFileSync.sync(stagingURL, full: false)
	}

	/// Renames into `trash/` (cheap and atomic); the content is deleted later by `emptyTrash`.
	public func moveToTrash(_ url: URL) throws {
		let target = trashURL.appendingPathComponent(UUID().uuidString, isDirectory: true)
		try fileManager.moveItem(at: url, to: target)
	}

	/// Moves staging leftovers (unless a download is building one) and releases that the state doesn't reference to the trash.
	/// Only renames, so it's cheap; [emptyTrash] deletes them later.
	public func trashUnreferenced(keeping: Set<String>, includingStaging: Bool) {
		var items = ((try? fileManager.contentsOfDirectory(at: releasesURL, includingPropertiesForKeys: nil)) ?? []).filter { !keeping.contains($0.lastPathComponent) }
		if includingStaging {
			items += (try? fileManager.contentsOfDirectory(at: stagingURL, includingPropertiesForKeys: nil)) ?? []
		}
		for item in items {
			try? moveToTrash(item)
		}
	}

	public func emptyTrash() {
		for item in (try? fileManager.contentsOfDirectory(at: trashURL, includingPropertiesForKeys: nil)) ?? [] {
			try? fileManager.removeItem(at: item)
		}
	}
}

public enum HCPFileSync {
	/// Flushes a file or folder. On Apple platforms `fsync` only hands the data to the drive, `F_FULLFSYNC` (`full`) also
	/// flushes the drive cache, which then covers everything written before.
	public static func sync(_ url: URL, full: Bool = true) throws {
		let fd = open(url.path, O_RDONLY)
		guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
		defer { close(fd) }
		#if canImport(Darwin)
			if full, fcntl(fd, F_FULLFSYNC) == 0 { return }
		#endif
		guard fsync(fd) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
	}

	/// Flushes all files and folders below `url` (children first).
	public static func syncTree(_ url: URL, full: Bool) throws {
		let keys: [URLResourceKey] = [.isDirectoryKey]
		guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys) else { return }
		var directories: [URL] = []
		for case let item as URL in enumerator {
			if (try? item.resourceValues(forKeys: Set(keys)).isDirectory) == true {
				directories.append(item)
			} else {
				try sync(item, full: full)
			}
		}
		for directory in directories.reversed() {
			try sync(directory, full: full)
		}
		try sync(url, full: full)
	}
}
