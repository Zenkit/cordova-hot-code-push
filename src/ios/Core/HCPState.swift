import Foundation

/// What the running app is: native version and the release bundled with it.
public struct HCPNativeVersion: Equatable {
	public let appVersion: String
	public let buildVersion: String
	public let bundleRelease: String

	public init(appVersion: String, buildVersion: String, bundleRelease: String) {
		self.appVersion = appVersion
		self.buildVersion = buildVersion
		self.bundleRelease = bundleRelease
	}
}

/// Persisted plugin state (`web-updates/state.json`).
public struct HCPState: Codable, Equatable {
	public var schema = 1
	/// Release served instead of the bundle, nil = bundle.
	public var active: String?
	/// Downloaded and complete, installed by `installUpdate`.
	public var pending: String?
	public var appVersion: String
	public var buildVersion: String
	public var bundleRelease: String
	/// The 1.x plugin's files and preferences are gone.
	public var legacyCleanupDone = false

	public init(native: HCPNativeVersion, legacyCleanupDone: Bool = false) {
		appVersion = native.appVersion
		buildVersion = native.buildVersion
		bundleRelease = native.bundleRelease
		self.legacyCleanupDone = legacyCleanupDone
	}

	/// The state to use at startup.
	/// Any change of the native app or of the bundled release (store update, reinstall of a dev build) drops downloaded releases:
	/// the bundle always matches its native code. Releases without their completion marker are dropped too.
	public static func atStartup(stored: HCPState?, native: HCPNativeVersion, isComplete: (String) -> Bool) -> HCPState {
		guard var state = stored, state.schema == 1 else {
			return HCPState(native: native, legacyCleanupDone: stored?.legacyCleanupDone ?? false)
		}
		if state.appVersion != native.appVersion || state.buildVersion != native.buildVersion || state.bundleRelease != native.bundleRelease {
			return HCPState(native: native, legacyCleanupDone: state.legacyCleanupDone)
		}
		if let active = state.active, !isComplete(active) {
			state.active = nil
			state.pending = nil
		}
		if let pending = state.pending, !isComplete(pending) {
			state.pending = nil
		}
		return state
	}

	/// Releases that must not be deleted.
	public var referencedReleases: Set<String> {
		Set([active, pending].compactMap { $0 })
	}
}
