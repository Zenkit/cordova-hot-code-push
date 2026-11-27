package com.zenkit.hotcodepush.core

import org.json.JSONArray
import org.json.JSONObject
import java.net.URI
import java.net.URLEncoder

/** `chcp.json`: where the content lives and which release it is. */
class ApplicationConfig(val data: ByteArray) {
	val contentUrl: String
	val release: String

	init {
		val json = try {
			JSONObject(String(data, Charsets.UTF_8))
		} catch (error: Exception) {
			throw HcpError.NewApplicationConfigIsInvalid("not JSON")
		}
		release = json.optString("release")
		contentUrl = json.optString("content_url")
		if (release.isEmpty() || contentUrl.isEmpty()) {
			throw HcpError.NewApplicationConfigIsInvalid("expected content_url and release")
		}
		if (!isSafeRelease(release)) {
			throw HcpError.NewApplicationConfigIsInvalid("release \"$release\" can't be used as a folder name")
		}
		try {
			URI(contentUrl)
		} catch (error: Exception) {
			throw HcpError.NewApplicationConfigIsInvalid("invalid content_url")
		}
	}

	/** URL of a file of this release (relative to `content_url`). */
	fun urlForFile(file: String): String {
		val base = if (contentUrl.endsWith("/")) contentUrl else "$contentUrl/"
		return base + file.split("/").joinToString("/") { URLEncoder.encode(it, "UTF-8").replace("+", "%20") }
	}

	companion object {
		/** The release is used as a folder name. */
		fun isSafeRelease(release: String) = release != "." && release != ".." && release.all { it.isLetterOrDigit() || it in "._-" }
	}
}

/** `chcp.manifest`: the files of a release with their MD5 hashes. */
class Manifest(val data: ByteArray) {
	/** file path (relative, `/`-separated) → lowercase MD5 hex */
	val files: Map<String, String>

	init {
		val entries = try {
			JSONArray(String(data, Charsets.UTF_8))
		} catch (error: Exception) {
			throw HcpError.UpdateIsInvalid("chcp.manifest is not a list")
		}
		val result = HashMap<String, String>()
		for (index in 0 until entries.length()) {
			val entry = entries.optJSONObject(index) ?: throw HcpError.UpdateIsInvalid("invalid chcp.manifest entry")
			val file = entry.optString("file")
			val hash = entry.optString("hash")
			if (!isSafePath(file) || hash.isEmpty()) {
				throw HcpError.UpdateIsInvalid("invalid chcp.manifest entry")
			}
			if (isBundleOnlyPath(file)) throw HcpError.UpdateIsInvalid("$file must come from the app bundle")
			result[file] = hash.lowercase()
		}
		files = result
	}

	data class Diff(val download: List<String>, val copy: List<String>)

	/** What it takes to get from this (current) manifest to [new]. Removed files are simply not part of the new release. */
	fun diff(new: Manifest): Diff {
		val download = mutableListOf<String>()
		val copy = mutableListOf<String>()
		for ((file, hash) in new.files.toSortedMap()) {
			if (files[file] == hash) copy.add(file) else download.add(file)
		}
		return Diff(download, copy)
	}

	companion object {
		/** Cordova's own files, built with the native code: always served from the bundle, never part of a release. */
		fun isBundleOnlyPath(path: String) = path == "cordova.js" || path == "cordova_plugins.js" || path.startsWith("plugins/")

		/** Relative path without `..`, `.`, empty segments or a leading slash. */
		fun isSafePath(path: String): Boolean {
			if (path.isEmpty() || path.startsWith("/") || path.contains("\\")) return false
			return path.split("/").all { it.isNotEmpty() && it != "." && it != ".." }
		}
	}
}
