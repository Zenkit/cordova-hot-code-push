package com.zenkit.hotcodepush.core

import java.io.File
import java.io.InputStream
import java.security.MessageDigest
import java.util.concurrent.ExecutionException
import java.util.concurrent.Executors
import java.util.concurrent.Future
import java.util.concurrent.TimeUnit

/** A complete release: the bundled www (Android assets) or a downloaded release folder. */
interface Release {
	val config: ApplicationConfig
	val manifest: Manifest

	fun open(file: String): InputStream
}

class DirectoryRelease(val dir: File) : Release {
	override val config = ApplicationConfig(File(dir, "chcp.json").readBytes())
	override val manifest = Manifest(File(dir, "chcp.manifest").readBytes())

	override fun open(file: String): InputStream = File(dir, file).inputStream()
}

data class VersionInfo(val currentWebVersion: String, val readyToInstallWebVersion: String?, val appVersion: String, val buildVersion: String)

/** Downloads and installs releases. One download at a time; `installUpdate` while a download runs is refused. */
class Updater(
	private val storage: Storage,
	private val bundle: Release,
	private val native: NativeVersion,
	initialState: State,
	private val http: HttpClient,
	private val configUrl: String,
	private val serving: ServingState,
	private val startPage: String = "index.html",
	/** Debug builds only (fake update server); release builds require https for the config and the content. */
	private val allowInsecureHttp: Boolean = false,
	private val parallelDownloads: Int = 4,
	private val log: (String) -> Unit = {},
) {
	@Volatile
	var state: State = initialState
		private set

	private val lock = Any()
	private var fetching = false

	private fun currentRelease(): Release = state.active?.let { DirectoryRelease(storage.releaseDir(it)) } ?: bundle

	private fun save(newState: State) {
		storage.saveState(newState)
		state = newState
	}

	// Fetch

	/**
	 * Reserves the download slot on the calling thread, so a second request fails right away with
	 * [HcpError.DownloadAlreadyInProgress] instead of waiting in a queue. Then run [fetchReserved] in the background.
	 */
	fun reserveFetch() {
		synchronized(lock) {
			if (fetching) throw HcpError.DownloadAlreadyInProgress
			fetching = true
		}
	}

	/** Blocking, call it off the main thread after [reserveFetch]. */
	fun fetchReserved(): ApplicationConfig {
		try {
			return fetch()
		} finally {
			synchronized(lock) { fetching = false }
		}
	}

	/** Blocking: [reserveFetch] + [fetchReserved]. */
	fun fetchUpdate(): ApplicationConfig {
		reserveFetch()
		return fetchReserved()
	}

	/** The hashes come over the same connection as the files: plain http would let the network replace the app's code. */
	private fun isSecure(url: String) = allowInsecureHttp || url.startsWith("https://", ignoreCase = true)

	private fun fetch(): ApplicationConfig {
		if (!isSecure(configUrl)) throw HcpError.FailedToDownloadApplicationConfig("$configUrl isn't https")
		val configData = try {
			http.data(configUrl)
		} catch (error: Exception) {
			throw HcpError.FailedToDownloadApplicationConfig(error.toString())
		}
		val newConfig = ApplicationConfig(configData)
		if (!isSecure(newConfig.contentUrl)) throw HcpError.NewApplicationConfigIsInvalid("content_url ${newConfig.contentUrl} isn't https")
		val current = currentRelease()

		synchronized(lock) {
			if (newConfig.release == current.config.release) {
				// The server is back on the served release: a downloaded release was withdrawn.
				state.pending?.let { pending ->
					save(state.copy(pending = null))
					runCatching { storage.moveToTrash(storage.releaseDir(pending)) }
					log("Dropped pending release $pending, the server serves ${newConfig.release} again")
				}
				throw HcpError.NothingToUpdate
			}
			if (newConfig.release == state.pending) throw HcpError.NothingToUpdate
		}

		val manifestData = try {
			http.data(newConfig.urlForFile("chcp.manifest"))
		} catch (error: Exception) {
			throw HcpError.FailedToDownloadContentManifest(error.toString())
		}
		val newManifest = Manifest(manifestData)
		if (startPage !in newManifest.files) throw HcpError.UpdateIsInvalid("the release has no $startPage")
		val diff = current.manifest.diff(newManifest)
		log("Release ${newConfig.release}: ${diff.download.size} files to download, ${diff.copy.size} to copy")

		val staging = try {
			storage.prepareStaging(newConfig.release)
		} catch (error: Exception) {
			throw HcpError.FailedToCopyNewContentFiles(error.toString())
		}
		try {
			// Files that can't be copied intact (missing or changed in the current release) are downloaded instead
			val notCopied = copyFiles(diff.copy, current, staging, newManifest)
			downloadFiles(diff.download + notCopied, newConfig, newManifest, staging)
			try {
				File(staging, "chcp.json").writeBytes(newConfig.data)
				File(staging, "chcp.manifest").writeBytes(newManifest.data)
				storage.commit(staging, newConfig.release, newManifest)
			} catch (error: HcpError) {
				throw error
			} catch (error: Exception) {
				throw HcpError.FailedToCopyNewContentFiles(error.toString())
			}
		} catch (error: Exception) {
			runCatching { storage.moveToTrash(staging) }
			throw error
		}

		synchronized(lock) {
			val previousPending = state.pending
			save(state.copy(pending = newConfig.release))
			if (previousPending != null && previousPending != newConfig.release) {
				runCatching { storage.moveToTrash(storage.releaseDir(previousPending)) }
			}
		}
		return newConfig
	}

	/** Copies and verifies unchanged files; returns the ones that couldn't be copied intact. */
	private fun copyFiles(files: List<String>, source: Release, destination: File, manifest: Manifest): List<String> {
		val failed = mutableListOf<String>()
		for (file in files) {
			val target = File(destination, file)
			val ok = try {
				target.parentFile?.mkdirs()
				source.open(file).use { input -> target.outputStream().use { input.copyTo(it) } }
				md5(target) == manifest.files[file]
			} catch (error: Exception) {
				false
			}
			if (!ok) {
				target.delete()
				failed.add(file)
			}
		}
		if (failed.isNotEmpty()) log("${failed.size} files couldn't be copied from the current release, downloading them")
		return failed
	}

	private fun downloadFiles(files: List<String>, config: ApplicationConfig, manifest: Manifest, destination: File) {
		if (files.isEmpty()) return
		val pool = Executors.newFixedThreadPool(parallelDownloads.coerceIn(1, files.size))
		try {
			val futures: List<Future<*>> = files.map { file ->
				pool.submit { download(file, config.urlForFile(file), manifest.files[file] ?: "", destination) }
			}
			for (future in futures) {
				try {
					future.get()
				} catch (error: ExecutionException) {
					throw (error.cause as? HcpError) ?: HcpError.FailedToDownloadUpdateFiles(error.cause.toString())
				}
			}
		} finally {
			// Blocking HTTP ignores the interrupt: wait, so nothing writes into the staging folder after we return
			pool.shutdownNow()
			pool.awaitTermination(2, TimeUnit.MINUTES)
		}
	}

	private fun download(file: String, url: String, expectedHash: String, destination: File) {
		val target = File(destination, file)
		try {
			target.parentFile?.mkdirs()
			http.download(url, target)
		} catch (error: Exception) {
			throw HcpError.FailedToDownloadUpdateFiles("$file: $error")
		}
		if (md5(target) != expectedHash) throw HcpError.UpdateIsInvalid("hash mismatch for $file")
	}

	// Install

	fun isUpdateAvailableForInstallation(): Pair<String, String>? {
		val current = state
		val pending = current.pending ?: return null
		if (!storage.isComplete(pending)) return null
		return pending to (current.active ?: native.bundleRelease)
	}

	/**
	 * Switches to the pending release. The state is written before the caller reloads the page,
	 * so the reloaded page finds nothing to install (no install loop).
	 */
	fun installUpdate(): String {
		synchronized(lock) {
			if (fetching) throw HcpError.CantInstallWhileDownloadInProgress
			val pending = state.pending
			if (pending == null || !storage.isComplete(pending)) throw HcpError.NothingToInstall
			val release = try {
				DirectoryRelease(storage.releaseDir(pending))
			} catch (error: Exception) {
				throw HcpError.UpdateIsInvalid(error.toString())
			}
			val previous = state.active
			save(state.copy(active = pending, pending = null))
			serving.current = ServingSnapshot(release.dir, release.manifest.files.keys, bundle.manifest.files.keys)
			if (previous != null && previous != pending) {
				runCatching { storage.moveToTrash(storage.releaseDir(previous)) }
			}
			log("Installed release $pending")
			return pending
		}
	}

	fun versionInfo(): VersionInfo {
		val current = state
		return VersionInfo(current.active ?: native.bundleRelease, current.pending, native.appVersion, native.buildVersion)
	}

	/** Deletes what failed downloads and installs left in the trash. Background work. */
	fun emptyTrash() = storage.emptyTrash()

	/**
	 * Background work after startup: delete leftovers, then (once) the 1.x plugin's files.
	 * Under the lock only cheap renames into the trash (so a release can't become referenced while it's deleted);
	 * the deleting happens outside, so installs don't wait for it. A download that started first keeps its staging folder.
	 * [legacy] must have finished when it returns: the flag is saved after it.
	 */
	fun cleanUp(legacy: () -> Unit) {
		synchronized(lock) { storage.trashUnreferenced(state.referencedReleases, includingStaging = !fetching) }
		storage.emptyTrash()
		if (!state.legacyCleanupDone) {
			legacy()
			synchronized(lock) { save(state.copy(legacyCleanupDone = true)) }
		}
	}

	companion object {
		fun md5(file: File): String {
			val digest = MessageDigest.getInstance("MD5")
			file.inputStream().use { input ->
				val buffer = ByteArray(1 shl 16)
				while (true) {
					val read = input.read(buffer)
					if (read < 0) break
					digest.update(buffer, 0, read)
				}
			}
			return digest.digest().joinToString("") { "%02x".format(it) }
		}
	}
}

/** Startup without network or slow file work (runs in `pluginInitialize`, before the start page loads). */
object Startup {
	/** [storageAvailable] false: the state couldn't be read. Serve the bundle and don't update or delete anything. */
	class Result(val state: State, val serving: ServingSnapshot, val storageAvailable: Boolean = true)

	fun run(storage: Storage, bundle: Release, native: NativeVersion): Result {
		val stored = when (val read = storage.readState()) {
			is Storage.StoredState.Missing -> null
			is Storage.StoredState.Found -> read.state
			is Storage.StoredState.Unreadable -> return Result(State(native), ServingSnapshot.bundleOnly(bundle.manifest.files.keys), false)
		}
		var state = State.atStartup(stored, native, storage::isComplete)
		var activeRelease: DirectoryRelease? = null
		state.active?.let { active ->
			activeRelease = runCatching { DirectoryRelease(storage.releaseDir(active)) }.getOrNull()
			if (activeRelease == null) state = state.copy(active = null, pending = null)
		}
		if (state != stored) runCatching { storage.saveState(state) }
		val bundleFiles = bundle.manifest.files.keys
		val serving = activeRelease?.let { ServingSnapshot(it.dir, it.manifest.files.keys, bundleFiles) } ?: ServingSnapshot.bundleOnly(bundleFiles)
		return Result(state, serving)
	}
}
