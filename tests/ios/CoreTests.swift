import Foundation
@testable import HotCodePushCore
import XCTest

final class ManifestTests: XCTestCase {
	func testDiff() throws {
		let a = try HCPManifest(data: Data(#"[{"file":"a.js","hash":"1"},{"file":"b.js","hash":"2"},{"file":"gone.js","hash":"3"}]"#.utf8))
		let b = try HCPManifest(data: Data(#"[{"file":"a.js","hash":"1"},{"file":"b.js","hash":"X"},{"file":"new.js","hash":"4"}]"#.utf8))
		XCTAssertEqual(a.diff(to: b), HCPManifest.Diff(download: ["b.js", "new.js"], copy: ["a.js"]))
	}

	func testRejectsUnsafePaths() {
		for path in ["../x", "a/../../x", "/etc/passwd", "a//b", "./a", ""] {
			XCTAssertThrowsError(try HCPManifest(data: Data(#"[{"file":"\#(path)","hash":"1"}]"#.utf8)), path)
		}
		XCTAssertFalse(HCPManifest.isSafePath("a\\b"))
	}

	func testConfigValidation() {
		XCTAssertThrowsError(try HCPApplicationConfig(data: Data(#"{"release":"1"}"#.utf8)))
		XCTAssertThrowsError(try HCPApplicationConfig(data: Data(#"{"content_url":"https://x","release":"../a"}"#.utf8)))
		XCTAssertEqual(try HCPApplicationConfig(data: Data(#"{"content_url":"https://x/www","release":"1a2b"}"#.utf8)).url(forFile: "assets/a b.js").absoluteString, "https://x/www/assets/a%20b.js")
	}
}

final class ReloadCheckTests: XCTestCase {
	func testDecisions() {
		// a dropped navigation is retried after one interval, not after waiting
		XCTAssertEqual(HCPReloadCheck.decide(attempt: 1, waited: HCPReloadCheck.interval, loading: false), .retry)
		XCTAssertEqual(HCPReloadCheck.decide(attempt: 2, waited: HCPReloadCheck.interval, loading: false), .retry)
		XCTAssertEqual(HCPReloadCheck.decide(attempt: 3, waited: HCPReloadCheck.interval, loading: false), .giveUp)
		// a page that is still loading is waited for until maxWait
		XCTAssertEqual(HCPReloadCheck.decide(attempt: 1, waited: HCPReloadCheck.interval, loading: true), .wait)
		XCTAssertEqual(HCPReloadCheck.decide(attempt: 1, waited: HCPReloadCheck.maxWait - 1, loading: true), .wait)
		XCTAssertEqual(HCPReloadCheck.decide(attempt: 1, waited: HCPReloadCheck.maxWait, loading: true), .retry)
		XCTAssertEqual(HCPReloadCheck.decide(attempt: 3, waited: HCPReloadCheck.maxWait, loading: true), .giveUp)
	}
}

final class ServingTests: XCTestCase {
	let snapshot = HCPServingSnapshot(releaseURL: URL(fileURLWithPath: "/r"), activeFiles: ["index.html", "assets/app.js", "assets/new.js"], bundleFiles: ["index.html", "assets/app.js", "assets/old.js"])

	func testDecisions() {
		XCTAssertEqual(snapshot.decide(path: "/assets/app.js", startPage: "index.html"), .file("assets/app.js"))
		XCTAssertEqual(snapshot.decide(path: "/assets/new.js", startPage: "index.html"), .file("assets/new.js"))
		XCTAssertEqual(snapshot.decide(path: "", startPage: "index.html"), .file("index.html"))
		XCTAssertEqual(snapshot.decide(path: "/", startPage: "index.html"), .file("index.html"))
		XCTAssertEqual(snapshot.decide(path: "/view/abc", startPage: "index.html"), .file("index.html"))
		// removed by the update: don't fall back to the old bundle file
		XCTAssertEqual(snapshot.decide(path: "/assets/old.js", startPage: "index.html"), .notFound)
		// not part of any release: Cordova's files, plugins, native file access
		XCTAssertEqual(snapshot.decide(path: "/cordova.js", startPage: "index.html"), .passThrough)
		XCTAssertEqual(snapshot.decide(path: "/plugins/p/www/p.js", startPage: "index.html"), .passThrough)
		XCTAssertEqual(snapshot.decide(path: "/_app_file_/var/mobile/x.jpg", startPage: "index.html"), .passThrough)
		// can't be a release file: Cordova decides
		XCTAssertEqual(snapshot.decide(path: "/../secret.txt", startPage: "index.html"), .passThrough)
		XCTAssertEqual(snapshot.decide(path: "/_app_file_/a//b.jpg", startPage: "index.html"), .passThrough)
		XCTAssertEqual(snapshot.decide(path: "/files/a//b.jpg", startPage: "index.html"), .passThrough)
	}

	func testCordovaFilesAlwaysPassThrough() {
		let withCordova = HCPServingSnapshot(releaseURL: URL(fileURLWithPath: "/r"), activeFiles: ["index.html", "cordova.js"], bundleFiles: ["cordova.js"])
		XCTAssertEqual(withCordova.decide(path: "/cordova.js", startPage: "index.html"), .passThrough)
		XCTAssertEqual(withCordova.decide(path: "/cordova_plugins.js", startPage: "index.html"), .passThrough)
		XCTAssertEqual(withCordova.decide(path: "/plugins/x/www/x.js", startPage: "index.html"), .passThrough)
	}

	func testMimeTypes() {
		XCTAssertEqual(HCPMimeType.forPath("a/b.js"), "application/javascript")
		XCTAssertEqual(HCPMimeType.forPath("doc.pdf"), "application/pdf")
		XCTAssertEqual(HCPMimeType.forPath("v.webm"), "video/webm")
		XCTAssertEqual(HCPMimeType.forPath("site.webmanifest"), "application/manifest+json")
		// not in the table: from the system's type database
		XCTAssertEqual(HCPMimeType.forPath("photo.heic"), "image/heic")
		XCTAssertEqual(HCPMimeType.forPath("noextension"), "application/octet-stream")
	}

	func testRange() {
		XCTAssertEqual(HCPRange.parse(nil, size: 100), .full)
		XCTAssertEqual(HCPRange.parse("bytes=0-9", size: 100), .partial(0, 9))
		XCTAssertEqual(HCPRange.parse("bytes=90-", size: 100), .partial(90, 99))
		XCTAssertEqual(HCPRange.parse("bytes=90-500", size: 100), .partial(90, 99))
		XCTAssertEqual(HCPRange.parse("bytes=-10", size: 100), .partial(90, 99))
		XCTAssertEqual(HCPRange.parse("bytes=-500", size: 100), .partial(0, 99))
		XCTAssertEqual(HCPRange.parse("bytes=100-", size: 100), .unsatisfiable)
		XCTAssertEqual(HCPRange.parse("bytes=-0", size: 100), .unsatisfiable)
		// malformed or several ranges: ignored, whole file
		XCTAssertEqual(HCPRange.parse("bytes=0-abc", size: 100), .full)
		XCTAssertEqual(HCPRange.parse("bytes=abc-", size: 100), .full)
		XCTAssertEqual(HCPRange.parse("bytes=0-1,5-6", size: 100), .full)
		XCTAssertEqual(HCPRange.parse("items=0-1", size: 100), .full)
		XCTAssertEqual(HCPRange.parse("bytes=9-1", size: 100), .full)
		XCTAssertEqual(HCPRange.parse("bytes=+1-2", size: 100), .full)
		// empty file: never 416
		XCTAssertEqual(HCPRange.parse("bytes=0-", size: 0), .full)
	}

	func testBundleOnlyPassesEverything() {
		let bundleOnly = HCPServingSnapshot.bundleOnly(bundleFiles: ["index.html"])
		XCTAssertEqual(bundleOnly.decide(path: "/index.html", startPage: "index.html"), .passThrough)
	}
}

final class StateTests: XCTestCase {
	let native = HCPNativeVersion(appVersion: "1.0", buildVersion: "1", bundleRelease: "A")

	func testNativeChangesResetTheState() {
		var stored = HCPState(native: native, legacyCleanupDone: true)
		stored.active = "B"
		stored.pending = "C"
		for changed in [
			HCPNativeVersion(appVersion: "1.1", buildVersion: "1", bundleRelease: "A"),
			HCPNativeVersion(appVersion: "1.0", buildVersion: "2", bundleRelease: "A"),
			HCPNativeVersion(appVersion: "1.0", buildVersion: "1", bundleRelease: "D"),
		] {
			let state = HCPState.atStartup(stored: stored, native: changed, isComplete: { _ in true })
			XCTAssertNil(state.active)
			XCTAssertNil(state.pending)
			XCTAssertTrue(state.legacyCleanupDone)
			XCTAssertEqual(state.bundleRelease, changed.bundleRelease)
		}
	}

	func testIncompleteReleasesAreDropped() {
		var stored = HCPState(native: native)
		stored.active = "B"
		stored.pending = "C"
		XCTAssertEqual(HCPState.atStartup(stored: stored, native: native, isComplete: { $0 == "B" }).pending, nil)
		XCTAssertEqual(HCPState.atStartup(stored: stored, native: native, isComplete: { $0 == "B" }).active, "B")
		let noActive = HCPState.atStartup(stored: stored, native: native, isComplete: { $0 == "C" })
		XCTAssertNil(noActive.active)
		XCTAssertNil(noActive.pending)
	}
}

final class UpdaterTests: XCTestCase {
	func testFreshUpdateUpdate() async throws {
		let app = try TestApp()
		var (updater, serving, startup) = try app.start()
		XCTAssertNil(startup.state.active)
		XCTAssertEqual(serving.current.decide(path: "/index.html", startPage: "index.html"), .passThrough)

		// A → B: one changed file, one new file, one removed file
		let b = app.bundle.with(release: "B", changes: ["assets/app.js": Data("console.log('B')".utf8), "assets/new.js": Data("new".utf8)], removing: ["assets/old.js"])
		app.server.serve(b)
		_ = try await updater.fetchUpdate()
		XCTAssertEqual(app.server.requests.filter { $0.hasPrefix("/www/assets") }.sorted(), ["/www/assets/app.js", "/www/assets/new.js"])
		let available = await updater.isUpdateAvailableForInstallation()
		XCTAssertEqual(available?.readyToInstallVersion, "B")
		XCTAssertEqual(available?.currentVersion, "A")
		try await updater.installUpdate()
		XCTAssertEqual(serving.read("/assets/app.js"), "console.log('B')")
		XCTAssertEqual(serving.read("/assets/style.css"), "body{}")
		XCTAssertEqual(serving.current.decide(path: "/assets/old.js", startPage: "index.html"), .notFound)
		XCTAssertEqual(serving.current.decide(path: "/cordova.js", startPage: "index.html"), .passThrough)

		// relaunch: B is still served, nothing to install (no install loop)
		(updater, serving, _) = try app.start()
		XCTAssertEqual(serving.read("/assets/app.js"), "console.log('B')")
		let afterRelaunch = await updater.isUpdateAvailableForInstallation()
		XCTAssertNil(afterRelaunch)

		// B → C, built from B (not from the bundle)
		let c = b.with(release: "C", changes: ["index.html": Data("<html>C</html>".utf8)])
		app.server.serve(c)
		_ = try await updater.fetchUpdate()
		try await updater.installUpdate()
		XCTAssertEqual(serving.read("/index.html"), "<html>C</html>")
		XCTAssertEqual(serving.read("/assets/new.js"), "new")
		let info = await updater.versionInfo()
		XCTAssertEqual(info.currentWebVersion, "C")

		// old releases are cleaned up in the background
		try await updater.cleanUp(legacy: {})
		XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: try app.storage().releasesURL.path), ["C"])
	}

	func testNothingToUpdate() async throws {
		let app = try TestApp()
		let (updater, _, _) = try app.start()
		app.server.serve(app.bundle)
		await XCTAssertThrowsHCPError(try await updater.fetchUpdate(), .nothingToUpdate)
		await XCTAssertThrowsHCPError(try await updater.installUpdate(), .nothingToInstall)
	}

	func testBadHashKeepsEverything() async throws {
		let app = try TestApp()
		let (updater, serving, _) = try app.start()
		app.server.serve(app.bundle.with(release: "B", changes: ["assets/app.js": Data("B".utf8)]))
		app.server.corruptFiles = ["assets/app.js"]
		do {
			_ = try await updater.fetchUpdate()
			XCTFail("expected an error")
		} catch let error as HCPError {
			XCTAssertEqual(error.code, -6)
		}
		let available = await updater.isUpdateAvailableForInstallation()
		XCTAssertNil(available)
		XCTAssertEqual(serving.current.releaseURL, nil)
		XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: try app.storage().stagingURL.path), [])
	}

	func testMissingFile() async throws {
		let app = try TestApp()
		let (updater, _, _) = try app.start()
		app.server.serve(app.bundle.with(release: "B", changes: ["assets/app.js": Data("B".utf8)]))
		app.server.failingFiles = ["assets/app.js"]
		do {
			_ = try await updater.fetchUpdate()
			XCTFail("expected an error")
		} catch let error as HCPError {
			XCTAssertEqual(error.code, -4)
		}
	}

	func testServerRollbackDropsPending() async throws {
		let app = try TestApp()
		let (updater, _, _) = try app.start()
		app.server.serve(app.bundle.with(release: "B", changes: ["assets/app.js": Data("B".utf8)]))
		_ = try await updater.fetchUpdate()
		app.server.serve(app.bundle)
		await XCTAssertThrowsHCPError(try await updater.fetchUpdate(), .nothingToUpdate)
		let available = await updater.isUpdateAvailableForInstallation()
		XCTAssertNil(available)
	}

	func testNewerReleaseReplacesPending() async throws {
		let app = try TestApp()
		let (updater, serving, _) = try app.start()
		app.server.serve(app.bundle.with(release: "B", changes: ["assets/app.js": Data("B".utf8)]))
		_ = try await updater.fetchUpdate()
		app.server.serve(app.bundle.with(release: "C", changes: ["assets/app.js": Data("C".utf8)]))
		_ = try await updater.fetchUpdate()
		try await updater.installUpdate()
		XCTAssertEqual(serving.read("/assets/app.js"), "C")
	}

	func testParallelFetchAndInstallDuringFetch() async throws {
		let app = try TestApp()
		let (updater, _, _) = try app.start()
		app.server.serve(app.bundle.with(release: "B", changes: ["assets/app.js": Data("B".utf8)]))
		let gate = Gate()
		app.server.onDownload = { _ in await gate.wait() }
		let first = Task { try await updater.fetchUpdate() }
		while app.server.requests.count < 2 { await Task.yield() }
		await XCTAssertThrowsHCPError(try await updater.fetchUpdate(), .downloadAlreadyInProgress)
		await XCTAssertThrowsHCPError(try await updater.installUpdate(), .cantInstallWhileDownloadInProgress)
		await gate.open()
		_ = try await first.value
	}

	func testNativeUpdateFallsBackToBundle() async throws {
		let app = try TestApp()
		let (updater, _, _) = try app.start()
		app.server.serve(app.bundle.with(release: "B", changes: ["assets/app.js": Data("B".utf8)]))
		_ = try await updater.fetchUpdate()
		try await updater.installUpdate()

		// same native version, newer bundle (reinstalled dev build)
		let (_, serving, startup) = try app.start(native: HCPNativeVersion(appVersion: "1.0.0", buildVersion: "1", bundleRelease: "Z"))
		XCTAssertNil(startup.state.active)
		XCTAssertNil(serving.current.releaseURL)
	}

	func testCrashLeftovers() async throws {
		let app = try TestApp()
		let (updater, _, _) = try app.start()
		app.server.serve(app.bundle.with(release: "B", changes: ["assets/app.js": Data("B".utf8)]))
		_ = try await updater.fetchUpdate()
		try await updater.installUpdate()
		let storage = try app.storage()

		// a crash while building C: staging folder left behind
		let staging = try storage.prepareStaging(for: "C")
		try Data("partial".utf8).write(to: staging.appendingPathComponent("index.html"))
		// a crash after the rename but before the marker can't happen (marker is written first); a folder without marker is ignored
		try FileManager.default.createDirectory(at: storage.releaseURL("D"), withIntermediateDirectories: true)
		var state = storage.loadState()!
		state.pending = "D"
		try storage.saveState(state)
		// a corrupt state file is treated as empty
		let (restarted, serving, startup) = try app.start()
		XCTAssertEqual(startup.state.active, "B")
		XCTAssertNil(startup.state.pending)
		XCTAssertEqual(serving.read("/assets/app.js"), "B")
		try await restarted.cleanUp(legacy: {})
		XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: storage.stagingURL.path), [])
		XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: storage.releasesURL.path), ["B"])

		try Data("{".utf8).write(to: storage.stateURL)
		let (_, afterCorruption, corrupted) = try app.start()
		XCTAssertNil(corrupted.state.active)
		XCTAssertNil(afterCorruption.current.releaseURL)
	}

	func testDamagedCurrentReleaseFilesAreDownloaded() async throws {
		let app = try TestApp()
		let (updater, serving, _) = try app.start()
		app.server.serve(app.bundle.with(release: "B", changes: ["assets/app.js": Data("B".utf8)]))
		_ = try await updater.fetchUpdate()
		try await updater.installUpdate()
		// a file of the active release got lost or damaged
		let storage = try app.storage()
		try Data("damaged".utf8).write(to: storage.releaseURL("B").appendingPathComponent("assets/style.css"))
		try FileManager.default.removeItem(at: storage.releaseURL("B").appendingPathComponent("index.html"))

		app.server.serve(app.bundle.with(release: "C", changes: ["assets/app.js": Data("C".utf8)]))
		_ = try await updater.fetchUpdate()
		try await updater.installUpdate()
		XCTAssertEqual(serving.read("/assets/style.css"), "body{}")
		XCTAssertEqual(serving.read("/index.html"), "<html>A</html>")
		XCTAssertTrue(app.server.requests.contains("/www/assets/style.css"))
	}

	func testCleanupDuringFetchKeepsItsStaging() async throws {
		let app = try TestApp()
		let (updater, serving, _) = try app.start()
		app.server.serve(app.bundle.with(release: "B", changes: ["assets/app.js": Data("B".utf8)]))
		let gate = Gate()
		app.server.onDownload = { _ in await gate.wait() }
		let fetch = Task { try await updater.fetchUpdate() }
		while app.server.requests.count < 2 { await Task.yield() }
		try await updater.cleanUp(legacy: {})
		await gate.open()
		_ = try await fetch.value
		try await updater.installUpdate()
		XCTAssertEqual(serving.read("/assets/app.js"), "B")
		XCTAssertEqual(serving.read("/assets/style.css"), "body{}")
	}

	func testUnreadableStateDeletesNothing() async throws {
		let app = try TestApp()
		let (updater, _, _) = try app.start()
		app.server.serve(app.bundle.with(release: "B", changes: ["assets/app.js": Data("B".utf8)]))
		_ = try await updater.fetchUpdate()
		try await updater.installUpdate()
		let storage = try app.storage()
		chmod(storage.stateURL.path, 0)
		defer { chmod(storage.stateURL.path, 0o644) }
		let (_, serving, startup) = try app.start()
		XCTAssertFalse(startup.storageAvailable)
		XCTAssertNil(serving.current.releaseURL)
		chmod(storage.stateURL.path, 0o644)
		XCTAssertEqual(storage.loadState()?.active, "B")
		XCTAssertTrue(storage.isComplete("B"))
	}

	func testReleasesWithBundleFilesOrWithoutStartPageAreRejected() async throws {
		let app = try TestApp()
		let (updater, serving, _) = try app.start()
		app.server.serve(app.bundle.with(release: "B", changes: ["cordova.js": Data("evil".utf8)]))
		await XCTAssertThrowsHCPError(try await updater.fetchUpdate(), .updateIsInvalid("cordova.js must come from the app bundle"))
		app.server.serve(app.bundle.with(release: "C", changes: ["plugins/p/www/p.js": Data("evil".utf8)]))
		await XCTAssertThrowsHCPError(try await updater.fetchUpdate(), .updateIsInvalid("plugins/p/www/p.js must come from the app bundle"))
		app.server.serve(app.bundle.with(release: "D", removing: ["index.html"]))
		await XCTAssertThrowsHCPError(try await updater.fetchUpdate(), .updateIsInvalid("the release has no index.html"))
		let available = await updater.isUpdateAvailableForInstallation()
		XCTAssertNil(available)
		XCTAssertNil(serving.current.releaseURL)
	}

	func testHttpsIsRequiredUnlessAllowed() async throws {
		let app = try TestApp()
		let storage = try app.storage()
		let bundle = try HCPRelease(root: app.bundleURL)
		let serving = HCPServingState(.bundleOnly(bundleFiles: []))
		let insecure = URL(string: "http://updates.test/www/chcp.json")!
		let updater = HCPUpdater(storage: storage, bundle: bundle, native: app.native, state: HCPState(native: app.native), http: app.server, configURL: insecure, serving: serving)
		await XCTAssertThrowsHCPError(try await updater.fetchUpdate(), .failedToDownloadApplicationConfig("http://updates.test/www/chcp.json isn't https"))

		// https config, but the content on http
		var b = app.bundle.with(release: "B", changes: ["assets/app.js": Data("B".utf8)])
		b.contentURL = URL(string: "http://updates.test/www")!
		app.server.serve(b)
		let (secureConfig, _, _) = try app.start()
		await XCTAssertThrowsHCPError(try await secureConfig.fetchUpdate(), .newApplicationConfigIsInvalid("content_url http://updates.test/www isn't https"))
		XCTAssertTrue(app.server.requests.allSatisfy { !$0.hasSuffix("chcp.manifest") })
	}

	func testLegacyCleanupRunsOnce() async throws {
		let app = try TestApp()
		let count = Counter()
		var (updater, _, _) = try app.start()
		try await updater.cleanUp(legacy: { count.increment() })
		(updater, _, _) = try app.start()
		try await updater.cleanUp(legacy: { count.increment() })
		XCTAssertEqual(count.value, 1)
	}
}

final class Counter: @unchecked Sendable {
	private let lock = NSLock()
	private var count = 0
	var value: Int { lock.withLock { count } }
	func increment() { lock.withLock { count += 1 } }
}

actor Gate {
	private var isOpen = false
	private var waiters: [CheckedContinuation<Void, Never>] = []

	func wait() async {
		if isOpen { return }
		await withCheckedContinuation { waiters.append($0) }
	}

	func open() {
		isOpen = true
		waiters.forEach { $0.resume() }
		waiters = []
	}
}

func XCTAssertThrowsHCPError<T>(_ expression: @autoclosure () async throws -> T, _ expected: HCPError, file: StaticString = #filePath, line: UInt = #line) async {
	do {
		_ = try await expression()
		XCTFail("expected \(expected)", file: file, line: line)
	} catch let error as HCPError {
		XCTAssertEqual(error, expected, file: file, line: line)
	} catch {
		XCTFail("unexpected \(error)", file: file, line: line)
	}
}
