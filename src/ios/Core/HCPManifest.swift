import Foundation

/// `chcp.json`: where the content lives and which release it is.
public struct HCPApplicationConfig: Equatable {
	public let contentURL: URL
	public let release: String
	/// The raw file, written unchanged into a release folder.
	public let data: Data

	public init(data: Data) throws {
		guard
			let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
			let release = object["release"] as? String, !release.isEmpty,
			let content = object["content_url"] as? String, let contentURL = URL(string: content)
		else {
			throw HCPError.newApplicationConfigIsInvalid("expected content_url and release")
		}
		guard HCPApplicationConfig.isSafeRelease(release) else {
			throw HCPError.newApplicationConfigIsInvalid("release \"\(release)\" can't be used as a folder name")
		}
		self.contentURL = contentURL
		self.release = release
		self.data = data
	}

	/// The release is used as a folder name.
	static func isSafeRelease(_ release: String) -> Bool {
		let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
		return release.unicodeScalars.allSatisfy { allowed.contains($0) } && release != "." && release != ".."
	}

	/// URL of a file of this release (relative to `content_url`).
	public func url(forFile file: String) -> URL {
		var base = contentURL.absoluteString
		if !base.hasSuffix("/") { base += "/" }
		let encoded = file.split(separator: "/").map { String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }.joined(separator: "/")
		return URL(string: base + encoded)!
	}
}

/// `chcp.manifest`: the files of a release with their MD5 hashes.
public struct HCPManifest: Equatable {
	/// file path (relative, `/`-separated) → lowercase MD5 hex
	public let files: [String: String]
	public let data: Data

	public init(data: Data) throws {
		guard let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
			throw HCPError.updateIsInvalid("chcp.manifest is not a list")
		}
		var files: [String: String] = [:]
		for entry in entries {
			guard let file = entry["file"] as? String, let hash = entry["hash"] as? String, HCPManifest.isSafePath(file) else {
				throw HCPError.updateIsInvalid("invalid chcp.manifest entry")
			}
			guard !HCPManifest.isBundleOnlyPath(file) else {
				throw HCPError.updateIsInvalid("\(file) must come from the app bundle")
			}
			files[file] = hash.lowercased()
		}
		self.files = files
		self.data = data
	}

	/// Cordova's own files, built with the native code: always served from the bundle, never part of a release.
	public static func isBundleOnlyPath(_ path: String) -> Bool {
		path == "cordova.js" || path == "cordova_plugins.js" || path.hasPrefix("plugins/")
	}

	/// Relative path without `..`, `.`, empty segments or a leading slash.
	static func isSafePath(_ path: String) -> Bool {
		if path.isEmpty || path.hasPrefix("/") || path.contains("\\") { return false }
		return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
	}

	public struct Diff: Equatable {
		/// New or changed files, to download.
		public var download: [String]
		/// Same path and hash, to copy from the current release.
		public var copy: [String]
	}

	/// What it takes to get from `self` (current) to `new`. Removed files are simply not part of the new release.
	public func diff(to new: HCPManifest) -> Diff {
		var diff = Diff(download: [], copy: [])
		for (file, hash) in new.files.sorted(by: { $0.key < $1.key }) {
			if files[file] == hash {
				diff.copy.append(file)
			} else {
				diff.download.append(file)
			}
		}
		return diff
	}
}
