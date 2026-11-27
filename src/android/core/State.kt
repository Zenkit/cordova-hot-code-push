package com.zenkit.hotcodepush.core

import org.json.JSONObject

/** What the running app is: native version and the release bundled with it. */
data class NativeVersion(val appVersion: String, val buildVersion: String, val bundleRelease: String)

/** Persisted plugin state (`web-updates/state.json`), the same format as on iOS. */
data class State(
	val active: String? = null,
	val pending: String? = null,
	val appVersion: String,
	val buildVersion: String,
	val bundleRelease: String,
	val legacyCleanupDone: Boolean = false,
	val schema: Int = 1,
) {
	constructor(native: NativeVersion, legacyCleanupDone: Boolean = false) :
		this(null, null, native.appVersion, native.buildVersion, native.bundleRelease, legacyCleanupDone)

	/** Releases that must not be deleted. */
	val referencedReleases: Set<String> get() = setOfNotNull(active, pending)

	fun toJson(): String =
		JSONObject()
			.put("schema", schema)
			.put("active", active ?: JSONObject.NULL)
			.put("pending", pending ?: JSONObject.NULL)
			.put("appVersion", appVersion)
			.put("buildVersion", buildVersion)
			.put("bundleRelease", bundleRelease)
			.put("legacyCleanupDone", legacyCleanupDone)
			.toString()

	companion object {
		fun fromJson(text: String): State? =
			try {
				val json = JSONObject(text)
				State(
					active = json.optString("active").takeIf { !json.isNull("active") && it.isNotEmpty() },
					pending = json.optString("pending").takeIf { !json.isNull("pending") && it.isNotEmpty() },
					appVersion = json.getString("appVersion"),
					buildVersion = json.getString("buildVersion"),
					bundleRelease = json.getString("bundleRelease"),
					legacyCleanupDone = json.optBoolean("legacyCleanupDone", false),
					schema = json.optInt("schema", 0),
				)
			} catch (error: Exception) {
				null
			}

		/**
		 * The state to use at startup. Any change of the native app or of the bundled release (store update, reinstall of a dev build)
		 * drops downloaded releases: the bundle always matches its native code. Releases without their completion marker are dropped too.
		 */
		fun atStartup(stored: State?, native: NativeVersion, isComplete: (String) -> Boolean): State {
			if (stored == null || stored.schema != 1) {
				return State(native, stored?.legacyCleanupDone ?: false)
			}
			if (stored.appVersion != native.appVersion || stored.buildVersion != native.buildVersion || stored.bundleRelease != native.bundleRelease) {
				return State(native, stored.legacyCleanupDone)
			}
			var state = stored
			if (state.active != null && !isComplete(state.active!!)) {
				state = state.copy(active = null, pending = null)
			}
			if (state.pending != null && !isComplete(state.pending!!)) {
				state = state.copy(pending = null)
			}
			return state
		}
	}
}
