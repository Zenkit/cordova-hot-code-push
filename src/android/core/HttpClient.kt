package com.zenkit.hotcodepush.core

import java.io.File
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URI

interface HttpClient {
	fun data(url: String): ByteArray

	/** Downloads to [destination] (which must not exist yet). */
	fun download(url: String, destination: File)
}

class HttpStatusException(val url: String, val status: Int) : IOException("HTTP $status for $url")

/** HttpURLConnection without caches: every update check must see the server's current files. */
class UrlConnectionClient(private val timeoutMillis: Int = 60_000) : HttpClient {
	private fun open(url: String): HttpURLConnection {
		val connection = URI(url).toURL().openConnection() as HttpURLConnection
		connection.useCaches = false
		connection.connectTimeout = timeoutMillis
		connection.readTimeout = timeoutMillis
		connection.setRequestProperty("Cache-Control", "no-cache")
		val status = connection.responseCode
		if (status !in 200..299) {
			connection.disconnect()
			throw HttpStatusException(url, status)
		}
		return connection
	}

	override fun data(url: String): ByteArray {
		val connection = open(url)
		try {
			return connection.inputStream.use { it.readBytes() }
		} finally {
			connection.disconnect()
		}
	}

	override fun download(url: String, destination: File) {
		val connection = open(url)
		try {
			connection.inputStream.use { input -> destination.outputStream().use { input.copyTo(it) } }
		} finally {
			connection.disconnect()
		}
	}
}
