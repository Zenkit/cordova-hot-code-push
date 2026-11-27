package com.zenkit.hotcodepush.core

import java.io.File

sealed class ServeDecision {
	/** Not ours: Cordova serves it (bundle files like `cordova.js` and `plugins/`, other plugins' paths like cordova-plugin-file's). */
	object PassThrough : ServeDecision()

	/** Serve this file of the active release (relative path). */
	data class Serve(val path: String) : ServeDecision()

	/** Part of the bundle's release but removed by the active release. */
	object NotFound : ServeDecision()
}

/** What is served right now. Immutable, swapped as a whole on install. */
class ServingSnapshot(val releaseDir: File?, val activeFiles: Set<String>, val bundleFiles: Set<String>) {
	/**
	 * Decides for a path as cordova-android's asset loader passes it (no leading slash, decoded).
	 * Mirrors cordova-android: only the empty path is the start page.
	 */
	fun decide(path: String, startPage: String): ServeDecision {
		if (releaseDir == null) return ServeDecision.PassThrough
		val relative = path.trimStart('/').ifEmpty { startPage }
		if (Manifest.isBundleOnlyPath(relative)) return ServeDecision.PassThrough
		// Can't be a release file (manifests reject such paths), so it's not ours
		if (!Manifest.isSafePath(relative)) return ServeDecision.PassThrough
		if (relative in activeFiles) return ServeDecision.Serve(relative)
		if (relative in bundleFiles) return ServeDecision.NotFound
		return ServeDecision.PassThrough
	}

	companion object {
		fun bundleOnly(bundleFiles: Set<String>) = ServingSnapshot(null, emptySet(), bundleFiles)
	}
}

class ServingState(initial: ServingSnapshot) {
	@Volatile
	var current: ServingSnapshot = initial
}

object MimeTypes {
	/**
	 * Like cordova: JS gets a JavaScript type (ES modules need it), everything else by extension.
	 * [fallback] is the platform's type database (Android `MimeTypeMap`) for extensions not in the table.
	 */
	fun forPath(path: String, fallback: (String) -> String? = { null }): String {
		val extension = path.substringAfterLast('/').substringAfterLast('.', "").lowercase()
		return when (extension) {
			"html", "htm" -> "text/html"
			"js", "mjs" -> "application/javascript"
			"css" -> "text/css"
			"json", "manifest" -> "application/json"
			"svg" -> "image/svg+xml"
			"png" -> "image/png"
			"jpg", "jpeg" -> "image/jpeg"
			"gif" -> "image/gif"
			"webp" -> "image/webp"
			"ico" -> "image/x-icon"
			"woff" -> "font/woff"
			"woff2" -> "font/woff2"
			"ttf" -> "font/ttf"
			"otf" -> "font/otf"
			"eot" -> "application/vnd.ms-fontobject"
			"wasm" -> "application/wasm"
			"mp3" -> "audio/mpeg"
			"mp4" -> "video/mp4"
			"txt" -> "text/plain"
			"xml" -> "application/xml"
			"pdf" -> "application/pdf"
			"webm" -> "video/webm"
			"mov" -> "video/quicktime"
			"m4a" -> "audio/mp4"
			"ogg" -> "audio/ogg"
			"wav" -> "audio/wav"
			"avif" -> "image/avif"
			"webmanifest" -> "application/manifest+json"
			"map" -> "application/json"
			"csv" -> "text/csv"
			else -> extension.takeIf { it.isNotEmpty() }?.let(fallback) ?: "application/octet-stream"
		}
	}
}
