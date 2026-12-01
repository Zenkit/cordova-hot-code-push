import Foundation
import WebKit

/// Cordova bridge: serves the active release through the app scheme (`CDVPluginSchemeHandler`)
/// and exposes fetch/install to JavaScript. The update logic lives in `Core/`.
@objc(HCPPlugin)
final class HCPPlugin: CDVPlugin, CDVPluginSchemeHandler {
	private static let storageFolder = "web-updates"

	private var serving: HCPServingState?
	private var updater: HCPUpdater?
	/// Start page path without query, for matching requests.
	private var startPage = "index.html"
	/// Start page as configured (with its query), for the reload.
	private var startPageWithQuery = "index.html"
	private var eventCallbackId: String?
	/// Scheme tasks still wanted by WebKit. Only touched on the main thread.
	private var activeTasks = Set<ObjectIdentifier>()
	private let fileQueue = DispatchQueue(label: "hot-code-push.files", qos: .userInitiated, attributes: .concurrent)
	/// Attempt number of a reload after an install that hasn't finished loading yet (main thread only).
	/// The page can cancel our navigation (seen ~1 in 5 when the install runs while the client is still starting), so it's verified.
	private var pendingReload: Int?
	/// The start page was requested since the reload (a page finishing without that is the old page, not ours).
	private var startPageServedSinceReload = false
	private var pageLoadObserver: NSObjectProtocol?

	// MARK: Startup

	override func pluginInitialize() {
		super.pluginInitialize()
		startPageWithQuery = viewController.startPage ?? "index.html"
		startPage = Self.pathWithoutQuery(startPageWithQuery)
		do {
			let folder = viewController.webContentFolderName
			guard let bundleURL = Bundle.main.url(forResource: folder, withExtension: nil) else {
				throw HCPError.updateIsInvalid("bundle folder \(folder) not found")
			}
			let bundle = try HCPRelease(root: bundleURL)
			let native = HCPNativeVersion(
				appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
				buildVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
				bundleRelease: bundle.config.release
			)
			let applicationSupport = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
			let storage = try HCPStorage(root: applicationSupport.appendingPathComponent(Self.storageFolder, isDirectory: true))
			let startup = HCPStartup.run(storage: storage, bundle: bundle, native: native)
			let serving = HCPServingState(startup.serving)
			self.serving = serving
			guard startup.storageAvailable else {
				NSLog("[HCP] The state can't be read right now, serving the bundle without updates")
				return
			}

			guard let configURL = Self.configURL() else {
				NSLog("[HCP] No <chcp><config-file url=\"…\"/> in config.xml, updates are disabled")
				return
			}
			#if DEBUG
				let allowInsecureHTTP = true
			#else
				let allowInsecureHTTP = false
			#endif
			let updater = HCPUpdater(
				storage: storage, bundle: bundle, native: native, state: startup.state, http: HCPURLSessionClient(), configURL: configURL, serving: serving,
				startPage: startPage, allowInsecureHTTP: allowInsecureHTTP, log: { NSLog("[HCP] %@", $0) }
			)
			self.updater = updater
			NSLog("[HCP] Serving %@ (bundle %@), config %@", startup.state.active ?? "the bundle", bundle.config.release, configURL.absoluteString)

			Task.detached(priority: .utility) {
				try? await updater.cleanUp(legacy: { HCPPlugin.removeLegacyFiles() })
			}
		} catch {
			// Without the plugin Cordova serves the bundle, the app keeps working without updates.
			NSLog("[HCP] Disabled: %@", String(describing: error))
		}
	}

	/// `<chcp><config-file url="…"/></chcp>` from config.xml. Debug builds accept `-chcpConfigUrl <url>` as launch argument (for tests).
	private static func configURL() -> URL? {
		#if DEBUG
			if let override = UserDefaults.standard.string(forKey: "chcpConfigUrl"), let url = URL(string: override) {
				NSLog("[HCP] Using the config URL from the launch arguments")
				return url
			}
		#endif
		guard let configXML = Bundle.main.url(forResource: "config", withExtension: "xml"), let parser = XMLParser(contentsOf: configXML) else { return nil }
		let delegate = ConfigFileURLParser()
		parser.delegate = delegate
		parser.parse()
		return delegate.url.flatMap(URL.init(string:))
	}

	/// The 1.x plugin's copied www folders and preferences, and the web storage (localStorage, IndexedDB, …)
	/// of the old `file://` origin, which the app no longer uses since it runs on the app scheme.
	private static func removeLegacyFiles() {
		if let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
			let bundleId = Bundle.main.bundleIdentifier ?? ""
			try? FileManager.default.removeItem(at: applicationSupport.appendingPathComponent(bundleId).appendingPathComponent("cordova-hot-code-push-plugin"))
		}
		UserDefaults.standard.removeObject(forKey: "plugin_config")
		DispatchQueue.main.async {
			// WebKit lists the file:// origin with a localized name ("Local documents on your computer"), every web origin by its domain.
			// So the file origin is the record without a dot in its name; cookies are never touched.
			let store = WKWebsiteDataStore.default()
			var types = WKWebsiteDataStore.allWebsiteDataTypes()
			types.remove(WKWebsiteDataTypeCookies)
			store.fetchDataRecords(ofTypes: types) { records in
				let fileOrigin = records.filter { !$0.displayName.contains(".") && $0.displayName != "localhost" }
				guard !fileOrigin.isEmpty else { return }
				store.removeData(ofTypes: types, for: fileOrigin) {
					NSLog("[HCP] Removed the web storage of the old file:// origin (%@)", fileOrigin.map(\.displayName).joined(separator: ", "))
				}
			}
		}
	}

	private static func pathWithoutQuery(_ page: String) -> String {
		String(page.split(whereSeparator: { $0 == "?" || $0 == "#" }).first ?? "index.html")
	}

	// MARK: JavaScript API

	@objc(jsInit:)
	func jsInit(_ command: CDVInvokedUrlCommand) {
		eventCallbackId = command.callbackId
		let result = CDVPluginResult(status: .noResult)
		result.setKeepCallbackAs(true)
		commandDelegate.send(result, callbackId: command.callbackId)
	}

	@objc(jsFetchUpdate:)
	func jsFetchUpdate(_ command: CDVInvokedUrlCommand) {
		guard let updater else { return sendError(.failedToDownloadApplicationConfig("updates are disabled"), command) }
		Task {
			do {
				let config = try await updater.fetchUpdate()
				sendSuccess(["config": ["release": config.release, "content_url": config.contentURL.absoluteString]], command)
				sendEvent("chcp_updateIsReadyToInstall")
			} catch {
				let error = error as? HCPError ?? .failedToDownloadUpdateFiles(String(describing: error))
				sendError(error, command)
				if error != .nothingToUpdate { sendEvent("chcp_updateLoadFailed", error: error) }
			}
			await updater.emptyTrash()
		}
	}

	@objc(jsIsUpdateAvailableForInstallation:)
	func jsIsUpdateAvailableForInstallation(_ command: CDVInvokedUrlCommand) {
		guard let updater else { return sendError(.nothingToInstall, command) }
		Task {
			if let available = await updater.isUpdateAvailableForInstallation() {
				sendSuccess(["readyToInstallVersion": available.readyToInstallVersion, "currentVersion": available.currentVersion], command)
			} else {
				sendError(.nothingToInstall, command)
			}
		}
	}

	@objc(jsInstallUpdate:)
	func jsInstallUpdate(_ command: CDVInvokedUrlCommand) {
		guard let updater else { return sendError(.nothingToInstall, command) }
		Task {
			do {
				try await updater.installUpdate()
				sendSuccess(nil, command)
				await MainActor.run { self.reloadStartPage() }
				try? await Task.sleep(nanoseconds: 10_000_000_000)
				await updater.emptyTrash()
			} catch {
				let error = error as? HCPError ?? .failedToCopyNewContentFiles(String(describing: error))
				sendError(error, command)
				if error != .nothingToInstall { sendEvent("chcp_updateInstallFailed", error: error) }
			}
		}
	}

	@objc(jsGetVersionInfo:)
	func jsGetVersionInfo(_ command: CDVInvokedUrlCommand) {
		Task {
			let info = await updater?.versionInfo()
			sendSuccess([
				"currentWebVersion": info?.currentWebVersion ?? "",
				"readyToInstallWebVersion": info?.readyToInstallWebVersion ?? "",
				"previousWebVersion": "",
				"appVersion": info?.appVersion ?? "",
				"buildVersion": info?.buildVersion ?? "",
			], command)
		}
	}

	/// Loads the start page through the app scheme (a file URL would be remapped by cordova-ios to an absolute path).
	/// Verified: done when a page finishes loading after it. If none did and the web view isn't loading anymore, the navigation
	/// was dropped and it's retried (`HCPReloadCheck`). A page that is still loading is waited for, not interrupted.
	private func reloadStartPage(attempt: Int = 1) {
		if pageLoadObserver == nil {
			pageLoadObserver = NotificationCenter.default.addObserver(forName: NSNotification.Name.CDVPageDidLoad, object: nil, queue: .main) { [weak self] _ in
				guard let self, let attempt = self.pendingReload, self.startPageServedSinceReload else { return }
				NSLog("[HCP] Reloaded (attempt %d)", attempt)
				self.pendingReload = nil
			}
		}
		pendingReload = attempt
		startPageServedSinceReload = false
		checkReload(attempt: attempt, waited: 0)
		loadStartPage()
	}

	private func checkReload(attempt: Int, waited: Int) {
		let interval = HCPReloadCheck.interval
		DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(interval)) { [weak self] in
			guard let self, self.pendingReload == attempt else { return }
			let loading = (self.webViewEngine.engineWebView as? WKWebView)?.isLoading ?? false
			switch HCPReloadCheck.decide(attempt: attempt, waited: waited + interval, loading: loading) {
			case .wait:
				self.checkReload(attempt: attempt, waited: waited + interval)
			case .retry:
				NSLog("[HCP] The reload didn't complete, retrying")
				self.reloadStartPage(attempt: attempt + 1)
			case .giveUp:
				// The new release is already served: the old page must not keep running on its files.
				// Like Android: the start URL (the current page can be Cordova's error page), without checking again.
				NSLog("[HCP] The reload didn't complete, loading the start URL without checking")
				self.pendingReload = nil
				self.loadStartPage()
			}
		}
	}

	/// `<scheme>://<hostname>/<start page with query>` from the configuration (the current URL can be Cordova's error page).
	private func loadStartPage() {
		let scheme = viewController.appScheme ?? "app"
		let hostname = (commandDelegate.settings["hostname"] as? String) ?? "localhost"
		guard let url = URL(string: "\(scheme)://\(hostname)/\(startPageWithQuery)") else {
			NSLog("[HCP] Can't reload: invalid start URL")
			return
		}
		NSLog("[HCP] Reloading %@", url.absoluteString)
		_ = webViewEngine.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
	}

	private func sendSuccess(_ data: [String: Any]?, _ command: CDVInvokedUrlCommand) {
		let result = data.map { CDVPluginResult(status: .ok, messageAs: $0) } ?? CDVPluginResult(status: .ok)
		commandDelegate.send(result, callbackId: command.callbackId)
	}

	private func sendError(_ error: HCPError, _ command: CDVInvokedUrlCommand) {
		commandDelegate.send(CDVPluginResult(status: .error, messageAs: ["code": error.code, "description": error.description]), callbackId: command.callbackId)
	}

	private func sendEvent(_ name: String, error: HCPError? = nil) {
		guard let eventCallbackId else { return }
		var message: [String: Any] = ["event": name]
		if let error { message["error"] = ["code": error.code, "description": error.description] }
		let result = CDVPluginResult(status: .ok, messageAs: message)
		result.setKeepCallbackAs(true)
		commandDelegate.send(result, callbackId: eventCallbackId)
	}

	// MARK: Serving (CDVPluginSchemeHandler)

	func overrideSchemeTask(_ task: WKURLSchemeTask) -> Bool {
		guard let serving, let url = task.request.url, url.scheme == viewController.appScheme else { return false }
		let snapshot = serving.current
		switch snapshot.decide(path: url.path, startPage: startPage) {
		case .passThrough:
			return false
		case .notFound:
			activeTasks.insert(ObjectIdentifier(task))
			respond(task, status: 404, headers: ["Content-Type": "text/plain"], body: Data())
			return true
		case let .file(relative):
			guard let releaseURL = snapshot.releaseURL else { return false }
			activeTasks.insert(ObjectIdentifier(task))
			let fileURL = releaseURL.appendingPathComponent(relative)
			let range = task.request.value(forHTTPHeaderField: "Range")
			fileQueue.async { [weak self] in
				self?.serveFile(fileURL, relative: relative, range: range, to: task)
			}
			return true
		}
	}

	func stop(_ task: WKURLSchemeTask) {
		activeTasks.remove(ObjectIdentifier(task))
	}

	/// Reads on a background queue, talks to WebKit on the main thread (like cordova-ios's own handler);
	/// nothing is sent once WebKit stopped the task.
	private func serveFile(_ fileURL: URL, relative: String, range: String?, to task: WKURLSchemeTask) {
		guard let handle = try? FileHandle(forReadingFrom: fileURL), let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.uint64Value else {
			DispatchQueue.main.async { self.respond(task, status: 404, headers: ["Content-Type": "text/plain"], body: Data()) }
			return
		}
		defer { try? handle.close() }

		var start: UInt64 = 0
		var end: UInt64 = size == 0 ? 0 : size - 1
		var status = 200
		var headers = ["Content-Type": HCPMimeType.forPath(relative), "Cache-Control": "no-cache", "Accept-Ranges": "bytes"]
		switch HCPRange.parse(range, size: size) {
		case .full:
			break
		case let .partial(first, last):
			(start, end) = (first, last)
			status = 206
			headers["Content-Range"] = "bytes \(start)-\(end)/\(size)"
		case .unsatisfiable:
			DispatchQueue.main.async { self.respond(task, status: 416, headers: ["Content-Range": "bytes */\(size)"], body: Data()) }
			return
		}
		let length = size == 0 ? 0 : end - start + 1
		headers["Content-Length"] = String(length)

		let sentResponse = DispatchQueue.main.sync { () -> Bool in
			guard activeTasks.contains(ObjectIdentifier(task)), let url = task.request.url else { return false }
			task.didReceive(HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!)
			if relative == startPage, pendingReload != nil { startPageServedSinceReload = true }
			return true
		}
		guard sentResponse else { return }

		do {
			try handle.seek(toOffset: start)
			var remaining = length
			while remaining > 0 {
				let chunk = try handle.read(upToCount: Int(min(remaining, 512 * 1024))) ?? Data()
				if chunk.isEmpty { break }
				remaining -= UInt64(chunk.count)
				let stillActive = DispatchQueue.main.sync { () -> Bool in
					guard activeTasks.contains(ObjectIdentifier(task)) else { return false }
					task.didReceive(chunk)
					return true
				}
				if !stillActive { return }
			}
			if remaining > 0 { throw HCPError.failedToCopyNewContentFiles("\(relative) is shorter than expected") }
		} catch {
			NSLog("[HCP] Failed to read %@: %@", relative, String(describing: error))
			DispatchQueue.main.async {
				guard self.activeTasks.remove(ObjectIdentifier(task)) != nil else { return }
				task.didFailWithError(error)
			}
			return
		}
		DispatchQueue.main.async {
			guard self.activeTasks.remove(ObjectIdentifier(task)) != nil else { return }
			task.didFinish()
		}
	}

	/// Main thread only.
	private func respond(_ task: WKURLSchemeTask, status: Int, headers: [String: String], body: Data) {
		guard activeTasks.remove(ObjectIdentifier(task)) != nil, let url = task.request.url else { return }
		var headers = headers
		headers["Content-Length"] = String(body.count)
		task.didReceive(HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!)
		if !body.isEmpty { task.didReceive(body) }
		task.didFinish()
	}
}

/// Finds `<chcp><config-file url="…"/></chcp>`.
private final class ConfigFileURLParser: NSObject, XMLParserDelegate {
	var url: String?
	private var inChcp = false

	func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
		if elementName == "chcp" { inChcp = true }
		if inChcp, elementName == "config-file", url == nil { url = attributes["url"] }
	}

	func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
		if elementName == "chcp" { inChcp = false }
	}
}
