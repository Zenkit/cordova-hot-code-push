import com.zenkit.hotcodepush.core.ApplicationConfig
import com.zenkit.hotcodepush.core.DirectoryRelease
import com.zenkit.hotcodepush.core.FileSync
import com.zenkit.hotcodepush.core.HcpError
import com.zenkit.hotcodepush.core.HttpClient
import com.zenkit.hotcodepush.core.HttpStatusException
import com.zenkit.hotcodepush.core.Manifest
import com.zenkit.hotcodepush.core.MimeTypes
import com.zenkit.hotcodepush.core.NativeVersion
import com.zenkit.hotcodepush.core.ReloadCheck
import com.zenkit.hotcodepush.core.ServeDecision
import com.zenkit.hotcodepush.core.ServingSnapshot
import com.zenkit.hotcodepush.core.ServingState
import com.zenkit.hotcodepush.core.Startup
import com.zenkit.hotcodepush.core.State
import com.zenkit.hotcodepush.core.Storage
import com.zenkit.hotcodepush.core.Updater
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.nio.file.Files
import java.security.MessageDigest
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNull
import kotlin.test.assertTrue

const val CONFIG_URL = "https://updates.test/www/chcp.json"
const val CONTENT_URL = "https://updates.test/www"

fun md5(data: ByteArray) = MessageDigest.getInstance("MD5").digest(data).joinToString("") { "%02x".format(it) }

/** A release as files in memory. */
data class FakeRelease(val release: String, val files: Map<String, String>) {
	val config get() = JSONObject().put("content_url", CONTENT_URL).put("release", release).toString().toByteArray()
	val manifest get() =
		JSONArray(files.keys.sorted().map { JSONObject().put("file", it).put("hash", md5(files.getValue(it).toByteArray())) }).toString().toByteArray()

	fun write(dir: File, extra: Map<String, String> = emptyMap()) {
		for ((file, content) in files + extra) {
			File(dir, file).apply { parentFile.mkdirs() }.writeText(content)
		}
		File(dir, "chcp.json").writeBytes(config)
		File(dir, "chcp.manifest").writeBytes(manifest)
	}

	fun with(release: String, changes: Map<String, String> = emptyMap(), removing: List<String> = emptyList()) =
		FakeRelease(release, files + changes - removing.toSet())
}

class FakeServer : HttpClient {
	@Volatile var current: FakeRelease? = null
	/** content_url written into the served chcp.json */
	var contentUrl = CONTENT_URL
	val requests = java.util.Collections.synchronizedList(mutableListOf<String>())
	var corrupt = setOf<String>()
	var failing = setOf<String>()
	var beforeDownload: (String) -> Unit = {}

	private fun file(url: String): ByteArray {
		requests.add(url)
		val release = current ?: throw HttpStatusException(url, 503)
		if (url == CONFIG_URL) return JSONObject().put("content_url", contentUrl).put("release", release.release).toString().toByteArray()
		val file = url.removePrefix("$CONTENT_URL/")
		if (file == "chcp.manifest") return release.manifest
		if (file in failing) throw HttpStatusException(url, 500)
		val content = release.files[file] ?: throw HttpStatusException(url, 404)
		return (if (file in corrupt) content + "corrupt" else content).toByteArray()
	}

	override fun data(url: String) = file(url)

	override fun download(url: String, destination: File) {
		beforeDownload(url.removePrefix("$CONTENT_URL/"))
		destination.writeBytes(file(url))
	}
}

class TestApp {
	val root: File = Files.createTempDirectory("hcp-tests").toFile()
	val bundleDir = File(root, "bundle/www")
	val storageDir = File(root, "storage/web-updates")
	val server = FakeServer()
	var bundle = FakeRelease(
		"A",
		mapOf("index.html" to "<html>A</html>", "assets/app.js" to "console.log('A')", "assets/style.css" to "body{}", "assets/old.js" to "old"),
	)

	init {
		// cordova.js and plugins/ come from the native build and are not in the manifest.
		bundle.write(bundleDir, mapOf("cordova.js" to "cordova", "plugins/p/www/p.js" to "plugin"))
	}

	val native get() = NativeVersion("1.0.0", "1", bundle.release)

	fun storage() = Storage(storageDir, FileSync.jvm)

	class Running(val updater: Updater, val serving: ServingState, val startup: Startup.Result)

	fun start(native: NativeVersion = this.native): Running {
		val storage = storage()
		val bundleRelease = DirectoryRelease(bundleDir)
		val startup = Startup.run(storage, bundleRelease, native)
		val serving = ServingState(startup.serving)
		return Running(Updater(storage, bundleRelease, native, startup.state, server, CONFIG_URL, serving), serving, startup)
	}
}

fun ServingState.read(path: String): String? {
	val snapshot = current
	val decision = snapshot.decide(path, "index.html")
	return if (decision is ServeDecision.Serve) File(snapshot.releaseDir, decision.path).readText() else null
}

class ManifestTest {
	@Test
	fun diff() {
		val a = Manifest("""[{"file":"a.js","hash":"1"},{"file":"b.js","hash":"2"},{"file":"gone.js","hash":"3"}]""".toByteArray())
		val b = Manifest("""[{"file":"a.js","hash":"1"},{"file":"b.js","hash":"X"},{"file":"new.js","hash":"4"}]""".toByteArray())
		assertEquals(Manifest.Diff(listOf("b.js", "new.js"), listOf("a.js")), a.diff(b))
	}

	@Test
	fun rejectsUnsafePaths() {
		for (path in listOf("../x", "a/../../x", "/etc/passwd", "a//b", "./a", "")) {
			assertFailsWith<HcpError.UpdateIsInvalid>(path) { Manifest("""[{"file":"$path","hash":"1"}]""".toByteArray()) }
		}
		assertFalse(Manifest.isSafePath("a\\b"))
	}

	@Test
	fun config() {
		assertFailsWith<HcpError.NewApplicationConfigIsInvalid> { ApplicationConfig("""{"release":"1"}""".toByteArray()) }
		assertFailsWith<HcpError.NewApplicationConfigIsInvalid> { ApplicationConfig("""{"content_url":"https://x","release":"../a"}""".toByteArray()) }
		assertEquals(
			"https://x/www/assets/a%20b.js",
			ApplicationConfig("""{"content_url":"https://x/www","release":"1a2b"}""".toByteArray()).urlForFile("assets/a b.js"),
		)
	}
}

class ReloadCheckTest {
	@Test
	fun decisions() {
		val interval = ReloadCheck.INTERVAL_MS
		val maxWait = ReloadCheck.MAX_WAIT_MS
		// a dropped navigation is retried after one interval, not after waiting
		assertEquals(ReloadCheck.Decision.RETRY, ReloadCheck.decide(1, interval, loading = false))
		assertEquals(ReloadCheck.Decision.RETRY, ReloadCheck.decide(2, interval, loading = false))
		assertEquals(ReloadCheck.Decision.GIVE_UP, ReloadCheck.decide(3, interval, loading = false))
		// a page that is still loading is waited for until MAX_WAIT_MS
		assertEquals(ReloadCheck.Decision.WAIT, ReloadCheck.decide(1, interval, loading = true))
		assertEquals(ReloadCheck.Decision.WAIT, ReloadCheck.decide(1, maxWait - interval, loading = true))
		assertEquals(ReloadCheck.Decision.RETRY, ReloadCheck.decide(1, maxWait, loading = true))
		assertEquals(ReloadCheck.Decision.GIVE_UP, ReloadCheck.decide(3, maxWait, loading = true))
	}
}

class ServingTest {
	private val snapshot = ServingSnapshot(File("/r"), setOf("index.html", "assets/app.js", "assets/new.js"), setOf("index.html", "assets/app.js", "assets/old.js"))

	@Test
	fun decisions() {
		assertEquals(ServeDecision.Serve("assets/app.js"), snapshot.decide("assets/app.js", "index.html"))
		assertEquals(ServeDecision.Serve("index.html"), snapshot.decide("", "index.html"))
		// cordova-android only maps the empty path to the start page
		assertEquals(ServeDecision.PassThrough, snapshot.decide("view/abc", "index.html"))
		assertEquals(ServeDecision.NotFound, snapshot.decide("assets/old.js", "index.html"))
		assertEquals(ServeDecision.PassThrough, snapshot.decide("cordova.js", "index.html"))
		assertEquals(ServeDecision.PassThrough, snapshot.decide("plugins/p/www/p.js", "index.html"))
		// cordova-plugin-file serves picked files through the same asset loader
		assertEquals(ServeDecision.PassThrough, snapshot.decide("__cdvfile_files__/photo.jpg", "index.html"))
		// can't be a release file: Cordova (or cordova-plugin-file) decides
		assertEquals(ServeDecision.PassThrough, snapshot.decide("../secret.txt", "index.html"))
		assertEquals(ServeDecision.PassThrough, snapshot.decide("__cdvfile_files__/dir//a.jpg", "index.html"))
		assertEquals(ServeDecision.PassThrough, ServingSnapshot.bundleOnly(setOf("index.html")).decide("index.html", "index.html"))
	}

	@Test
	fun cordovaFilesAlwaysPassThrough() {
		val withCordova = ServingSnapshot(File("/r"), setOf("index.html", "cordova.js"), setOf("cordova.js"))
		for (path in listOf("cordova.js", "cordova_plugins.js", "plugins/x/www/x.js")) {
			assertEquals(ServeDecision.PassThrough, withCordova.decide(path, "index.html"), path)
		}
	}

	@Test
	fun mimeTypes() {
		assertEquals("application/javascript", MimeTypes.forPath("a/b.js"))
		assertEquals("application/pdf", MimeTypes.forPath("doc.pdf"))
		assertEquals("video/webm", MimeTypes.forPath("v.webm"))
		assertEquals("image/heic", MimeTypes.forPath("photo.heic") { if (it == "heic") "image/heic" else null })
		assertEquals("application/octet-stream", MimeTypes.forPath("photo.unknown") { null })
		assertEquals("application/octet-stream", MimeTypes.forPath("dir.v2/noextension") { "wrong" })
	}
}

class StateTest {
	private val native = NativeVersion("1.0", "1", "A")

	@Test
	fun nativeChangesResetTheState() {
		val stored = State(native, legacyCleanupDone = true).copy(active = "B", pending = "C")
		for (changed in listOf(NativeVersion("1.1", "1", "A"), NativeVersion("1.0", "2", "A"), NativeVersion("1.0", "1", "D"))) {
			val state = State.atStartup(stored, changed) { true }
			assertNull(state.active)
			assertNull(state.pending)
			assertTrue(state.legacyCleanupDone)
		}
	}

	@Test
	fun incompleteReleasesAreDropped() {
		val stored = State(native).copy(active = "B", pending = "C")
		assertEquals("B", State.atStartup(stored, native) { it == "B" }.active)
		assertNull(State.atStartup(stored, native) { it == "B" }.pending)
		assertNull(State.atStartup(stored, native) { it == "C" }.active)
	}

	@Test
	fun jsonRoundTrip() {
		val state = State(native).copy(active = "B")
		assertEquals(state, State.fromJson(state.toJson()))
		assertNull(State.fromJson("{"))
	}
}

class UpdaterTest {
	private val app = TestApp()

	@AfterTest
	fun cleanUp() {
		app.root.deleteRecursively()
	}

	@Test
	fun freshUpdateUpdate() {
		var running = app.start()
		assertEquals(ServeDecision.PassThrough, running.serving.current.decide("index.html", "index.html"))

		val b = app.bundle.with("B", mapOf("assets/app.js" to "console.log('B')", "assets/new.js" to "new"), listOf("assets/old.js"))
		app.server.current = b
		running.updater.fetchUpdate()
		assertEquals(listOf("assets/app.js", "assets/new.js"), app.server.requests.filter { it.startsWith("$CONTENT_URL/assets") }.map { it.removePrefix("$CONTENT_URL/") }.sorted())
		assertEquals("B" to "A", running.updater.isUpdateAvailableForInstallation())
		running.updater.installUpdate()
		assertEquals("console.log('B')", running.serving.read("assets/app.js"))
		assertEquals("body{}", running.serving.read("assets/style.css"))
		assertEquals(ServeDecision.NotFound, running.serving.current.decide("assets/old.js", "index.html"))

		running = app.start()
		assertEquals("console.log('B')", running.serving.read("assets/app.js"))
		assertNull(running.updater.isUpdateAvailableForInstallation())

		app.server.current = b.with("C", mapOf("index.html" to "<html>C</html>"))
		running.updater.fetchUpdate()
		running.updater.installUpdate()
		assertEquals("<html>C</html>", running.serving.read(""))
		assertEquals("new", running.serving.read("assets/new.js"))
		assertEquals("C", running.updater.versionInfo().currentWebVersion)

		running.updater.cleanUp {}
		assertEquals(listOf("C"), app.storage().releasesDir.list()!!.toList())
	}

	@Test
	fun nothingToUpdate() {
		val running = app.start()
		app.server.current = app.bundle
		assertIs<HcpError.NothingToUpdate>(assertFailsWith<HcpError> { running.updater.fetchUpdate() })
		assertIs<HcpError.NothingToInstall>(assertFailsWith<HcpError> { running.updater.installUpdate() })
	}

	@Test
	fun badHashAndMissingFile() {
		val running = app.start()
		app.server.current = app.bundle.with("B", mapOf("assets/app.js" to "B"))
		app.server.corrupt = setOf("assets/app.js")
		assertEquals(-6, assertFailsWith<HcpError> { running.updater.fetchUpdate() }.code)
		app.server.corrupt = emptySet()
		app.server.failing = setOf("assets/app.js")
		assertEquals(-4, assertFailsWith<HcpError> { running.updater.fetchUpdate() }.code)
		assertNull(running.updater.isUpdateAvailableForInstallation())
		assertNull(running.serving.current.releaseDir)
		assertEquals(0, app.storage().stagingDir.list()!!.size)
	}

	@Test
	fun serverRollbackDropsPending() {
		val running = app.start()
		app.server.current = app.bundle.with("B", mapOf("assets/app.js" to "B"))
		running.updater.fetchUpdate()
		app.server.current = app.bundle
		assertFailsWith<HcpError.NothingToUpdate> { running.updater.fetchUpdate() }
		assertNull(running.updater.isUpdateAvailableForInstallation())
	}

	@Test
	fun newerReleaseReplacesPending() {
		val running = app.start()
		app.server.current = app.bundle.with("B", mapOf("assets/app.js" to "B"))
		running.updater.fetchUpdate()
		app.server.current = app.bundle.with("C", mapOf("assets/app.js" to "C"))
		running.updater.fetchUpdate()
		running.updater.installUpdate()
		assertEquals("C", running.serving.read("assets/app.js"))
	}

	@Test
	fun parallelFetchAndInstallDuringFetch() {
		val running = app.start()
		app.server.current = app.bundle.with("B", mapOf("assets/app.js" to "B"))
		val started = CountDownLatch(1)
		val release = CountDownLatch(1)
		app.server.beforeDownload = {
			started.countDown()
			release.await()
		}
		val executor = Executors.newSingleThreadExecutor()
		val first = executor.submit<Any> { running.updater.fetchUpdate() }
		started.await()
		assertFailsWith<HcpError.DownloadAlreadyInProgress> { running.updater.fetchUpdate() }
		assertFailsWith<HcpError.CantInstallWhileDownloadInProgress> { running.updater.installUpdate() }
		release.countDown()
		first.get()
		executor.shutdown()
	}

	@Test
	fun nativeUpdateFallsBackToBundle() {
		val running = app.start()
		app.server.current = app.bundle.with("B", mapOf("assets/app.js" to "B"))
		running.updater.fetchUpdate()
		running.updater.installUpdate()
		val restarted = app.start(NativeVersion("1.0.0", "1", "Z"))
		assertNull(restarted.startup.state.active)
		assertNull(restarted.serving.current.releaseDir)
	}

	@Test
	fun crashLeftovers() {
		val running = app.start()
		app.server.current = app.bundle.with("B", mapOf("assets/app.js" to "B"))
		running.updater.fetchUpdate()
		running.updater.installUpdate()
		val storage = app.storage()
		File(storage.prepareStaging("C"), "index.html").writeText("partial")
		storage.releaseDir("D").mkdirs()
		storage.saveState(storage.loadState()!!.copy(pending = "D"))

		val restarted = app.start()
		assertEquals("B", restarted.startup.state.active)
		assertNull(restarted.startup.state.pending)
		assertEquals("B", restarted.serving.read("assets/app.js"))
		restarted.updater.cleanUp {}
		assertEquals(0, storage.stagingDir.list()!!.size)
		assertEquals(listOf("B"), storage.releasesDir.list()!!.toList())

		storage.stateFile.writeText("{")
		val corrupted = app.start()
		assertNull(corrupted.startup.state.active)
		assertNull(corrupted.serving.current.releaseDir)
	}

	@Test
	fun damagedCurrentReleaseFilesAreDownloaded() {
		val running = app.start()
		app.server.current = app.bundle.with("B", mapOf("assets/app.js" to "B"))
		running.updater.fetchUpdate()
		running.updater.installUpdate()
		val storage = app.storage()
		File(storage.releaseDir("B"), "assets/style.css").writeText("damaged")
		File(storage.releaseDir("B"), "index.html").delete()

		app.server.current = app.bundle.with("C", mapOf("assets/app.js" to "C"))
		running.updater.fetchUpdate()
		running.updater.installUpdate()
		assertEquals("body{}", running.serving.read("assets/style.css"))
		assertEquals("<html>A</html>", running.serving.read(""))
		assertTrue("$CONTENT_URL/assets/style.css" in app.server.requests)
	}

	@Test
	fun cleanupDuringFetchKeepsItsStaging() {
		val running = app.start()
		app.server.current = app.bundle.with("B", mapOf("assets/app.js" to "B"))
		val started = CountDownLatch(1)
		val release = CountDownLatch(1)
		app.server.beforeDownload = {
			started.countDown()
			release.await()
		}
		val executor = Executors.newSingleThreadExecutor()
		val fetch = executor.submit<Any> { running.updater.fetchUpdate() }
		started.await()
		running.updater.cleanUp {}
		release.countDown()
		fetch.get()
		executor.shutdown()
		running.updater.installUpdate()
		assertEquals("B", running.serving.read("assets/app.js"))
	}

	@Test
	fun unreadableStateDeletesNothing() {
		val running = app.start()
		app.server.current = app.bundle.with("B", mapOf("assets/app.js" to "B"))
		running.updater.fetchUpdate()
		running.updater.installUpdate()
		val storage = app.storage()
		storage.stateFile.setReadable(false)
		try {
			val restarted = app.start()
			assertFalse(restarted.startup.storageAvailable)
			assertNull(restarted.serving.current.releaseDir)
		} finally {
			storage.stateFile.setReadable(true)
		}
		assertEquals("B", storage.loadState()?.active)
		assertTrue(storage.isComplete("B"))
	}

	@Test
	fun releasesWithBundleFilesOrWithoutStartPageAreRejected() {
		val running = app.start()
		app.server.current = app.bundle.with("B", mapOf("cordova.js" to "evil"))
		assertEquals("The update is invalid: cordova.js must come from the app bundle", assertFailsWith<HcpError.UpdateIsInvalid> { running.updater.fetchUpdate() }.message)
		app.server.current = app.bundle.with("C", mapOf("plugins/p/www/p.js" to "evil"))
		assertFailsWith<HcpError.UpdateIsInvalid> { running.updater.fetchUpdate() }
		app.server.current = app.bundle.with("D", removing = listOf("index.html"))
		assertEquals("The update is invalid: the release has no index.html", assertFailsWith<HcpError.UpdateIsInvalid> { running.updater.fetchUpdate() }.message)
		assertNull(running.updater.isUpdateAvailableForInstallation())
	}

	@Test
	fun httpsIsRequiredUnlessAllowed() {
		val storage = app.storage()
		val bundle = DirectoryRelease(app.bundleDir)
		val insecure = Updater(storage, bundle, app.native, State(app.native), app.server, "http://updates.test/www/chcp.json", ServingState(ServingSnapshot.bundleOnly(emptySet())))
		assertIs<HcpError.FailedToDownloadApplicationConfig>(assertFailsWith<HcpError> { insecure.fetchUpdate() })
		assertTrue(app.server.requests.isEmpty())

		app.server.current = app.bundle.with("B", mapOf("assets/app.js" to "B"))
		app.server.contentUrl = "http://updates.test/www"
		assertIs<HcpError.NewApplicationConfigIsInvalid>(assertFailsWith<HcpError> { app.start().updater.fetchUpdate() })
	}

	@Test
	fun secondFetchFailsWithoutWaiting() {
		val running = app.start()
		running.updater.reserveFetch()
		assertFailsWith<HcpError.DownloadAlreadyInProgress> { running.updater.reserveFetch() }
		assertFailsWith<HcpError.CantInstallWhileDownloadInProgress> { running.updater.installUpdate() }
		app.server.current = app.bundle
		assertFailsWith<HcpError.NothingToUpdate> { running.updater.fetchReserved() }
		running.updater.reserveFetch()
	}

	@Test
	fun legacyCleanupRunsOnce() {
		var count = 0
		app.start().updater.cleanUp { count++ }
		app.start().updater.cleanUp { count++ }
		assertEquals(1, count)
	}
}
