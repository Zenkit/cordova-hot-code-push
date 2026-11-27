package com.zenkit.hotcodepush.core

import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.io.RandomAccessFile
import java.util.UUID

/**
 * Flushes files and folders to permanent storage. Folders need the platform: Android uses `Os.fsync`
 * (min SDK 24 has no `FileChannel.open(Path)`), the JVM tests use [FileSync.jvm].
 */
class FileSync(private val syncDirectory: (File) -> Unit) {
	fun syncFile(file: File) {
		RandomAccessFile(file, "rw").use { it.fd.sync() }
	}

	fun syncDirectory(directory: File) = syncDirectory.invoke(directory)

	/** Flushes all files and folders below [root] (children first). */
	fun syncTree(root: File) {
		val directories = mutableListOf<File>()
		root.walkTopDown().forEach { if (it.isDirectory) directories.add(it) else syncFile(it) }
		directories.asReversed().forEach { syncDirectory(it) }
	}

	companion object {
		val jvm = FileSync { directory ->
			java.nio.channels.FileChannel.open(directory.toPath(), java.nio.file.StandardOpenOption.READ).use { it.force(true) }
		}
	}
}

/**
 * Files on disk (same layout as on iOS):
 *
 *     web-updates/
 *       state.json
 *       releases/<release>/   complete releases (with `.complete`)
 *       staging/<release>/    being written, never served
 *       trash/                deleted in the background
 *
 * A release only appears under `releases/` after all its files are written and flushed (atomic rename).
 * State changes are written before anything is moved to the trash.
 */
class Storage(val root: File, private val sync: FileSync) {
	val releasesDir = File(root, "releases")
	val stagingDir = File(root, "staging")
	val trashDir = File(root, "trash")
	val stateFile = File(root, "state.json")

	init {
		for (dir in listOf(releasesDir, stagingDir, trashDir)) {
			if (!dir.isDirectory && !dir.mkdirs()) throw IOException("Can't create $dir")
		}
	}

	sealed class StoredState {
		object Missing : StoredState()

		/** The file exists but can't be read right now. Nothing may be deleted. */
		object Unreadable : StoredState()

		/** Parsed state, null when the file is corrupt. */
		class Found(val state: State?) : StoredState()
	}

	fun readState(): StoredState {
		if (!stateFile.exists()) return StoredState.Missing
		val text = try {
			stateFile.readText()
		} catch (error: IOException) {
			return StoredState.Unreadable
		}
		return StoredState.Found(State.fromJson(text))
	}

	fun loadState(): State? = (readState() as? StoredState.Found)?.state

	/** temp file → flush → rename → flush the folder */
	fun saveState(state: State) {
		val temp = File(root, "state.json.tmp")
		FileOutputStream(temp).use {
			it.write(state.toJson().toByteArray())
			it.fd.sync()
		}
		if (!temp.renameTo(stateFile)) throw IOException("Can't replace $stateFile")
		sync.syncDirectory(root)
	}

	fun releaseDir(release: String) = File(releasesDir, release)

	fun isComplete(release: String) = File(releaseDir(release), COMPLETE_MARKER).isFile

	/** A new, empty staging folder for one attempt to build a release (unique, so a late writer of an earlier attempt can't touch it). */
	fun prepareStaging(release: String): File {
		val dir = File(stagingDir, "$release-${UUID.randomUUID()}")
		if (!dir.mkdirs()) throw IOException("Can't create $dir")
		return dir
	}

	/** Checks that every manifest file exists, flushes every file and folder of the staging release, writes the marker and moves it to `releases/`. */
	fun commit(staging: File, release: String, manifest: Manifest) {
		for (file in manifest.files.keys) {
			if (!File(staging, file).isFile) throw HcpError.FailedToCopyNewContentFiles("$file is missing")
		}
		sync.syncTree(staging)
		val marker = File(staging, COMPLETE_MARKER)
		FileOutputStream(marker).use { it.fd.sync() }
		sync.syncDirectory(staging)

		val target = releaseDir(release)
		if (target.exists()) moveToTrash(target)
		if (!staging.renameTo(target)) throw IOException("Can't move $staging to $target")
		sync.syncDirectory(releasesDir)
		sync.syncDirectory(stagingDir)
	}

	/** Renames into `trash/` (cheap and atomic); the content is deleted later by [cleanUp]. */
	fun moveToTrash(file: File) {
		if (!file.renameTo(File(trashDir, UUID.randomUUID().toString()))) throw IOException("Can't move $file to the trash")
	}

	/**
	 * Moves staging leftovers (unless a download is building one) and releases that the state doesn't reference to the trash.
	 * Only renames, so it's cheap; [emptyTrash] deletes them later.
	 */
	fun trashUnreferenced(keeping: Set<String>, includingStaging: Boolean) {
		val items = (releasesDir.listFiles()?.filter { it.name !in keeping } ?: emptyList()) +
			(if (includingStaging) stagingDir.listFiles()?.toList() ?: emptyList() else emptyList())
		items.forEach { runCatching { moveToTrash(it) } }
	}

	fun emptyTrash() {
		trashDir.listFiles()?.forEach { it.deleteRecursively() }
	}

	companion object {
		const val COMPLETE_MARKER = ".complete"
	}
}
