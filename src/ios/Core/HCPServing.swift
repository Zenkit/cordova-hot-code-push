import Foundation
import UniformTypeIdentifiers

public enum HCPServeDecision: Equatable {
	/// Not ours: Cordova serves it (bundle files like `cordova.js` and `plugins/`, native file access, other plugins).
	case passThrough
	/// Serve this file of the active release (relative path).
	case file(String)
	/// Part of the bundle's release but removed by the active release.
	case notFound
}

/// What is served right now. Immutable, swapped as a whole on install, so it can be read from any thread.
public struct HCPServingSnapshot {
	public let releaseURL: URL?
	public let activeFiles: Set<String>
	public let bundleFiles: Set<String>

	public init(releaseURL: URL?, activeFiles: Set<String>, bundleFiles: Set<String>) {
		self.releaseURL = releaseURL
		self.activeFiles = activeFiles
		self.bundleFiles = bundleFiles
	}

	public static func bundleOnly(bundleFiles: Set<String>) -> HCPServingSnapshot {
		HCPServingSnapshot(releaseURL: nil, activeFiles: [], bundleFiles: bundleFiles)
	}

	/// Decides for a request path (decoded, as `URL.path`). Mirrors cordova-ios's resolution:
	/// an empty path or a path without extension is the start page, `/_app_file_` is native file access.
	public func decide(path: String, startPage: String) -> HCPServeDecision {
		guard releaseURL != nil else { return .passThrough }
		if path.hasPrefix("/_app_file_") { return .passThrough }

		var relative = path
		while relative.hasPrefix("/") { relative.removeFirst() }
		if relative.isEmpty || (relative as NSString).pathExtension.isEmpty {
			relative = startPage
		}
		if HCPManifest.isBundleOnlyPath(relative) { return .passThrough }
		// Can't be a release file (manifests reject such paths), so it's not ours
		guard HCPManifest.isSafePath(relative) else { return .passThrough }

		if activeFiles.contains(relative) { return .file(relative) }
		if bundleFiles.contains(relative) { return .notFound }
		return .passThrough
	}
}

/// A `Range` request header, as far as a file server has to understand it.
public enum HCPRange: Equatable {
	/// No usable range (absent, malformed, several ranges, empty file): answer 200 with the whole file.
	case full
	/// 206 with these bytes (inclusive).
	case partial(UInt64, UInt64)
	/// 416: a valid range that starts beyond the file.
	case unsatisfiable

	/// `bytes=start-end`, `bytes=start-`, `bytes=-suffix`
	public static func parse(_ header: String?, size: UInt64) -> HCPRange {
		guard let header, size > 0, header.hasPrefix("bytes="), !header.contains(",") else { return .full }
		let parts = header.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false).map(String.init)
		guard parts.count == 2 else { return .full }
		func number(_ text: String) -> UInt64? {
			text.isEmpty || !text.allSatisfy(\.isASCII) || !text.allSatisfy(\.isNumber) ? nil : UInt64(text)
		}
		if parts[0].isEmpty {
			guard let suffix = number(parts[1]) else { return .full }
			return suffix == 0 ? .unsatisfiable : .partial(size - min(suffix, size), size - 1)
		}
		guard let start = number(parts[0]) else { return .full }
		let end: UInt64
		if parts[1].isEmpty {
			end = size - 1
		} else {
			guard let value = number(parts[1]) else { return .full }
			end = min(value, size - 1)
		}
		if start >= size { return .unsatisfiable }
		return end >= start ? .partial(start, end) : .full
	}
}

/// Checks the reload after an install, every `interval` seconds until a page finished loading the start page again.
public enum HCPReloadCheck {
	/// A dropped navigation (nothing loading, no page finished) is noticed after one interval.
	public static let interval = 1
	/// A page that is still loading is waited for this long, not interrupted.
	public static let maxWait = 30
	public static let maxAttempts = 3

	public enum Decision: Equatable {
		/// Check again after `interval`.
		case wait
		/// Load the start page again as the next attempt.
		case retry
		/// The last attempt failed: load the start page without checking it.
		case giveUp
	}

	/// For a reload that hasn't finished `waited` seconds after the attempt started.
	public static func decide(attempt: Int, waited: Int, loading: Bool) -> Decision {
		if loading, waited < maxWait { return .wait }
		return attempt < maxAttempts ? .retry : .giveUp
	}
}

/// Thread-safe holder of the current snapshot.
public final class HCPServingState {
	private let lock = NSLock()
	private var snapshot: HCPServingSnapshot

	public init(_ snapshot: HCPServingSnapshot) {
		self.snapshot = snapshot
	}

	public var current: HCPServingSnapshot {
		lock.lock()
		defer { lock.unlock() }
		return snapshot
	}

	public func update(_ snapshot: HCPServingSnapshot) {
		lock.lock()
		self.snapshot = snapshot
		lock.unlock()
	}
}

public enum HCPMimeType {
	/// Like cordova: JS gets a JavaScript type (ES modules need it), everything else by extension.
	public static func forPath(_ path: String) -> String {
		switch (path as NSString).pathExtension.lowercased() {
		case "html", "htm": return "text/html"
		case "js", "mjs": return "application/javascript"
		case "css": return "text/css"
		case "json", "manifest": return "application/json"
		case "svg": return "image/svg+xml"
		case "png": return "image/png"
		case "jpg", "jpeg": return "image/jpeg"
		case "gif": return "image/gif"
		case "webp": return "image/webp"
		case "ico": return "image/x-icon"
		case "woff": return "font/woff"
		case "woff2": return "font/woff2"
		case "ttf": return "font/ttf"
		case "otf": return "font/otf"
		case "eot": return "application/vnd.ms-fontobject"
		case "wasm": return "application/wasm"
		case "mp3": return "audio/mpeg"
		case "mp4": return "video/mp4"
		case "txt": return "text/plain"
		case "xml": return "application/xml"
		case "pdf": return "application/pdf"
		case "webm": return "video/webm"
		case "mov": return "video/quicktime"
		case "m4a": return "audio/mp4"
		case "ogg": return "audio/ogg"
		case "wav": return "audio/wav"
		case "avif": return "image/avif"
		case "webmanifest": return "application/manifest+json"
		case "map": return "application/json"
		case "csv": return "text/csv"
		default:
			// Same source as Cordova's own handler for everything else
			return UTType(filenameExtension: (path as NSString).pathExtension)?.preferredMIMEType ?? "application/octet-stream"
		}
	}
}
