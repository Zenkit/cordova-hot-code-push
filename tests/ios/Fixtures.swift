import CryptoKit
import Foundation
@testable import HotCodePushCore

/// A release as files in memory.
struct FakeRelease {
	var release: String
	var contentURL: URL
	var files: [String: Data]

	var config: Data {
		try! JSONSerialization.data(withJSONObject: ["content_url": contentURL.absoluteString, "release": release], options: [.sortedKeys])
	}

	var manifest: Data {
		let entries = files.keys.sorted().map { ["file": $0, "hash": FakeRelease.md5(files[$0]!)] }
		return try! JSONSerialization.data(withJSONObject: entries)
	}

	static func md5(_ data: Data) -> String {
		Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
	}

	/// Writes the release like a bundled www (with chcp.json and chcp.manifest, plus files that aren't in the manifest).
	func write(to root: URL, extraFiles: [String: Data] = [:]) throws {
		try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
		for (file, data) in files.merging(extraFiles, uniquingKeysWith: { a, _ in a }) {
			let url = root.appendingPathComponent(file)
			try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
			try data.write(to: url)
		}
		try config.write(to: root.appendingPathComponent("chcp.json"))
		try manifest.write(to: root.appendingPathComponent("chcp.manifest"))
	}

	func with(release: String, changes: [String: Data] = [:], removing: [String] = []) -> FakeRelease {
		var copy = self
		copy.release = release
		for (file, data) in changes { copy.files[file] = data }
		for file in removing { copy.files[file] = nil }
		return copy
	}
}

/// Serves releases from memory; counts requests and can fail on purpose.
final class FakeServer: HCPHTTPClient, @unchecked Sendable {
	let configURL = URL(string: "https://updates.test/www/chcp.json")!
	let contentURL = URL(string: "https://updates.test/www")!
	private let lock = NSLock()
	private var current: FakeRelease?
	private var _requests: [String] = []
	var failingFiles: Set<String> = []
	var corruptFiles: Set<String> = []
	/// Called before each file download (to pause or interleave other calls).
	var onDownload: (@Sendable (String) async -> Void)?

	var requests: [String] {
		lock.lock()
		defer { lock.unlock() }
		return _requests
	}

	func serve(_ release: FakeRelease?) {
		lock.lock()
		current = release
		lock.unlock()
	}

	private func file(for url: URL) throws -> Data {
		lock.lock()
		_requests.append(url.path)
		let release = current
		lock.unlock()
		guard let release else { throw HCPHTTPStatusError(url: url, status: 503) }
		if url == configURL { return release.config }
		let prefix = contentURL.path + "/"
		guard url.path.hasPrefix(prefix) else { throw HCPHTTPStatusError(url: url, status: 404) }
		let file = String(url.path.dropFirst(prefix.count))
		if file == "chcp.manifest" { return release.manifest }
		if file == "chcp.json" { return release.config }
		if failingFiles.contains(file) { throw HCPHTTPStatusError(url: url, status: 500) }
		guard let data = release.files[file] else { throw HCPHTTPStatusError(url: url, status: 404) }
		if corruptFiles.contains(file) { return data + Data("corrupt".utf8) }
		return data
	}

	func data(from url: URL) async throws -> Data {
		try file(for: url)
	}

	func download(from url: URL, to destination: URL) async throws {
		let prefix = contentURL.path + "/"
		await onDownload?(String(url.path.dropFirst(prefix.count)))
		try file(for: url).write(to: destination)
	}
}

/// A temporary app: bundle folder + storage folder.
final class TestApp {
	let root: URL
	let bundleURL: URL
	let storageURL: URL
	let server = FakeServer()
	var bundle: FakeRelease

	init(files: [String: Data]? = nil) throws {
		root = FileManager.default.temporaryDirectory.appendingPathComponent("hcp-tests-\(UUID().uuidString)", isDirectory: true)
		bundleURL = root.appendingPathComponent("bundle/www", isDirectory: true)
		storageURL = root.appendingPathComponent("storage/web-updates", isDirectory: true)
		bundle = FakeRelease(release: "A", contentURL: server.contentURL, files: files ?? [
			"index.html": Data("<html>A</html>".utf8),
			"assets/app.js": Data("console.log('A')".utf8),
			"assets/style.css": Data("body{}".utf8),
			"assets/old.js": Data("old".utf8),
		])
		// cordova.js and plugins/ come from the native build and are not in the manifest.
		try bundle.write(to: bundleURL, extraFiles: ["cordova.js": Data("cordova".utf8), "plugins/p/www/p.js": Data("plugin".utf8)])
	}

	deinit {
		try? FileManager.default.removeItem(at: root)
	}

	var native: HCPNativeVersion {
		HCPNativeVersion(appVersion: "1.0.0", buildVersion: "1", bundleRelease: bundle.release)
	}

	/// Starts the "app" like the plugin does: startup on the main thread, then the updater.
	func start(native: HCPNativeVersion? = nil) throws -> (HCPUpdater, HCPServingState, HCPStartup.Result) {
		let storage = try HCPStorage(root: storageURL)
		let bundleRelease = try HCPRelease(root: bundleURL)
		let startup = HCPStartup.run(storage: storage, bundle: bundleRelease, native: native ?? self.native)
		let serving = HCPServingState(startup.serving)
		let updater = HCPUpdater(storage: storage, bundle: bundleRelease, native: native ?? self.native, state: startup.state, http: server, configURL: server.configURL, serving: serving)
		return (updater, serving, startup)
	}

	func storage() throws -> HCPStorage {
		try HCPStorage(root: storageURL)
	}
}

extension HCPServingState {
	/// Reads a served file like the scheme handler would.
	func read(_ path: String, startPage: String = "index.html") -> String? {
		let snapshot = current
		guard case let .file(relative) = snapshot.decide(path: path, startPage: startPage) else { return nil }
		return (try? Data(contentsOf: snapshot.releaseURL!.appendingPathComponent(relative))).map { String(decoding: $0, as: UTF8.self) }
	}
}
