package com.zenkit.hotcodepush

import android.content.Context
import android.content.pm.ApplicationInfo
import android.content.res.AssetManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.system.Os
import android.system.OsConstants
import android.util.Log
import android.webkit.MimeTypeMap
import android.webkit.WebResourceResponse
import android.webkit.WebStorage
import androidx.webkit.WebViewAssetLoader
import com.zenkit.hotcodepush.core.ApplicationConfig
import com.zenkit.hotcodepush.core.FileSync
import com.zenkit.hotcodepush.core.HcpError
import com.zenkit.hotcodepush.core.Manifest
import com.zenkit.hotcodepush.core.MimeTypes
import com.zenkit.hotcodepush.core.NativeVersion
import com.zenkit.hotcodepush.core.Release
import com.zenkit.hotcodepush.core.ReloadCheck
import com.zenkit.hotcodepush.core.ServeDecision
import com.zenkit.hotcodepush.core.ServingState
import com.zenkit.hotcodepush.core.Startup
import com.zenkit.hotcodepush.core.Storage
import com.zenkit.hotcodepush.core.Updater
import com.zenkit.hotcodepush.core.UrlConnectionClient
import org.apache.cordova.CallbackContext
import org.apache.cordova.ConfigXmlParser
import org.apache.cordova.CordovaArgs
import org.apache.cordova.CordovaPlugin
import org.apache.cordova.CordovaPluginPathHandler
import org.apache.cordova.PluginResult
import org.json.JSONObject
import org.xmlpull.v1.XmlPullParser
import java.io.ByteArrayInputStream
import java.io.File
import java.io.FileInputStream
import java.io.InputStream
import java.util.concurrent.CountDownLatch
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/** The bundled www in the APK's assets. */
private class AssetRelease(private val assets: AssetManager) : Release {
	override val config = ApplicationConfig(assets.open("www/chcp.json").use { it.readBytes() })
	override val manifest = Manifest(assets.open("www/chcp.manifest").use { it.readBytes() })

	override fun open(file: String): InputStream = assets.open("www/$file")
}

/**
 * Cordova bridge: serves the active release through cordova-android's asset loader (`https://localhost`)
 * and exposes fetch/install to JavaScript. The update logic lives in `core/`.
 */
/**
 * One updater per process: a recreated activity gets a new plugin instance, which must not work on a second copy of the
 * state (it could save a stale state over an install). The executors live as long as the process, so nothing posted
 * after an activity is destroyed can hit a shut-down executor.
 */
private object HcpRuntime {
	var initialized = false
	var serving: ServingState? = null
	var updater: Updater? = null
	val background: ExecutorService = Executors.newSingleThreadExecutor()
	val fetcher: ExecutorService = Executors.newSingleThreadExecutor()
}

class HotCodePushPlugin : CordovaPlugin() {
	private var serving: ServingState? = null
	private var updater: Updater? = null
	private var startPage = "index.html"
	private var launchUrl: String? = null
	private var eventCallback: CallbackContext? = null
	private val main = Handler(Looper.getMainLooper())

	/** Attempt number of a reload after an install that hasn't finished loading yet (main thread only). */
	private var pendingReload: Int? = null

	/** The start page was requested since the reload (a page finishing without that is the old page, not ours). */
	@Volatile private var startPageServedSinceReload = false

	override fun pluginInitialize() {
		val context = cordova.context
		val parser = ConfigXmlParser().apply { parse(context) }
		launchUrl = parser.launchUrl
		startPage = Uri.parse(parser.launchUrl).path?.trimStart('/')?.ifEmpty { null } ?: "index.html"
		synchronized(HcpRuntime) {
			if (!HcpRuntime.initialized) {
				HcpRuntime.initialized = true
				initializeRuntime(context)
			}
			serving = HcpRuntime.serving
			updater = HcpRuntime.updater
		}
	}

	private fun initializeRuntime(context: Context) {
		try {

			val bundle = AssetRelease(context.assets)
			val packageInfo = context.packageManager.getPackageInfo(context.packageName, 0)
			@Suppress("DEPRECATION")
			val build = if (Build.VERSION.SDK_INT >= 28) packageInfo.longVersionCode else packageInfo.versionCode.toLong()
			val native = NativeVersion(packageInfo.versionName ?: "", build.toString(), bundle.config.release)
			val sync = FileSync { directory ->
				val fd = Os.open(directory.path, OsConstants.O_RDONLY, 0)
				try {
					Os.fsync(fd)
				} finally {
					Os.close(fd)
				}
			}
			val storage = Storage(File(context.noBackupFilesDir, STORAGE_FOLDER), sync)
			val startup = Startup.run(storage, bundle, native)
			val serving = ServingState(startup.serving)
			HcpRuntime.serving = serving
			if (!startup.storageAvailable) {
				Log.w(TAG, "The state can't be read right now, serving the bundle without updates")
				return
			}

			val configUrl = configUrl(context)
			if (configUrl == null) {
				Log.w(TAG, "No <chcp><config-file url=\"…\"/> in config.xml, updates are disabled")
				return
			}
			val updater = Updater(
				storage, bundle, native, startup.state, UrlConnectionClient(), configUrl, serving,
				startPage = startPage, allowInsecureHttp = isDebuggable(context), log = { Log.i(TAG, it) },
			)
			HcpRuntime.updater = updater
			Log.i(TAG, "Serving ${startup.state.active ?: "the bundle"} (bundle ${bundle.config.release}), config $configUrl")
			val appContext = context.applicationContext
			HcpRuntime.background.execute { runCatching { updater.cleanUp { removeLegacyFiles(appContext) } } }
		} catch (error: Exception) {
			// Without the plugin Cordova serves the bundle, the app keeps working without updates.
			Log.e(TAG, "Disabled", error)
		}
	}

	/** `<chcp><config-file url="…"/></chcp>` from config.xml. Debug builds accept the intent extra `chcpConfigUrl` (for tests). */
	private fun isDebuggable(context: Context) = context.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE != 0

	private fun configUrl(context: Context): String? {
		if (isDebuggable(context)) {
			cordova.activity?.intent?.getStringExtra("chcpConfigUrl")?.let {
				Log.i(TAG, "Using the config URL from the intent")
				return it
			}
		}
		val id = context.resources.getIdentifier("config", "xml", context.packageName)
		if (id == 0) return null
		val xml = context.resources.getXml(id)
		var inChcp = false
		while (xml.next() != XmlPullParser.END_DOCUMENT) {
			if (xml.eventType == XmlPullParser.START_TAG) {
				if (xml.name == "chcp") inChcp = true
				if (inChcp && xml.name == "config-file") return xml.getAttributeValue(null, "url")
			} else if (xml.eventType == XmlPullParser.END_TAG && xml.name == "chcp") {
				inChcp = false
			}
		}
		return null
	}

	/**
	 * The 1.x plugin's copied www folders and preferences, and the web storage (IndexedDB, …) of the old `file://` origin,
	 * which the app no longer uses since it runs on `https://localhost`. Returns when everything ran (the flag is saved after).
	 */
	private fun removeLegacyFiles(context: Context) {
		File(context.filesDir, "cordova-hot-code-push-plugin").deleteRecursively()
		context.deleteSharedPreferences("chcp_plugin_config_pref")
		val done = CountDownLatch(1)
		Handler(Looper.getMainLooper()).post {
			try {
				val storage = WebStorage.getInstance()
				storage.getOrigins { before ->
					val origins = (before as? Map<*, *>)?.keys?.map { it.toString() } ?: emptyList()
					// WebView lists it as "file:///"; delete every file origin it reports
					(origins.filter { it.startsWith("file:") } + "file://").distinct().forEach(storage::deleteOrigin)
					storage.getOrigins { after ->
						Log.i(TAG, "Removed the web storage of the old file:// origin (origins before: ${origins.joinToString()}, after: ${(after as? Map<*, *>)?.keys?.joinToString() ?: "?"})")
						done.countDown()
					}
				}
			} catch (error: Exception) {
				Log.w(TAG, "Can't remove the old file:// web storage", error)
				done.countDown()
			}
		}
		done.await(30, TimeUnit.SECONDS)
	}

	// JavaScript API

	override fun execute(action: String, args: CordovaArgs, callbackContext: CallbackContext): Boolean {
		when (action) {
			"jsInit" -> {
				eventCallback = callbackContext
				callbackContext.sendPluginResult(PluginResult(PluginResult.Status.NO_RESULT).apply { keepCallback = true })
			}
			"jsFetchUpdate" -> {
				val updater = updater ?: return error(callbackContext, HcpError.FailedToDownloadApplicationConfig("updates are disabled"))
				// Reserved here, so a second request (the client fetches on every resume) fails right away instead of queueing
				try {
					updater.reserveFetch()
				} catch (failure: HcpError) {
					return error(callbackContext, failure)
				}
				HcpRuntime.fetcher.execute {
					try {
						val config = updater.fetchReserved()
						callbackContext.success(JSONObject().put("config", JSONObject().put("release", config.release).put("content_url", config.contentUrl)))
						sendEvent("chcp_updateIsReadyToInstall")
					} catch (failure: Exception) {
						val hcpError = failure as? HcpError ?: HcpError.FailedToDownloadUpdateFiles(failure.toString())
						error(callbackContext, hcpError)
						if (hcpError !is HcpError.NothingToUpdate) sendEvent("chcp_updateLoadFailed", hcpError)
					}
					updater.emptyTrash()
				}
			}
			"jsIsUpdateAvailableForInstallation" -> {
				val available = updater?.isUpdateAvailableForInstallation()
				if (available == null) {
					error(callbackContext, HcpError.NothingToInstall)
				} else {
					callbackContext.success(JSONObject().put("readyToInstallVersion", available.first).put("currentVersion", available.second))
				}
			}
			"jsInstallUpdate" -> {
				val updater = updater ?: return error(callbackContext, HcpError.NothingToInstall)
				try {
					updater.installUpdate()
					callbackContext.success()
					main.post { reloadStartPage(1) }
					main.postDelayed({ HcpRuntime.background.execute { updater.emptyTrash() } }, 10_000)
				} catch (failure: Exception) {
					val hcpError = failure as? HcpError ?: HcpError.FailedToCopyNewContentFiles(failure.toString())
					error(callbackContext, hcpError)
					if (hcpError !is HcpError.NothingToInstall) sendEvent("chcp_updateInstallFailed", hcpError)
				}
			}
			"jsGetVersionInfo" -> {
				val info = updater?.versionInfo()
				callbackContext.success(
					JSONObject()
						.put("currentWebVersion", info?.currentWebVersion ?: "")
						.put("readyToInstallWebVersion", info?.readyToInstallWebVersion ?: "")
						.put("previousWebVersion", "")
						.put("appVersion", info?.appVersion ?: "")
						.put("buildVersion", info?.buildVersion ?: ""),
				)
			}
			else -> return false
		}
		return true
	}

	private fun error(callbackContext: CallbackContext, error: HcpError): Boolean {
		callbackContext.error(JSONObject().put("code", error.code).put("description", error.message))
		return true
	}

	private fun sendEvent(name: String, error: HcpError? = null) {
		val callback = eventCallback ?: return
		val message = JSONObject().put("event", name)
		if (error != null) message.put("error", JSONObject().put("code", error.code).put("description", error.message))
		callback.sendPluginResult(PluginResult(PluginResult.Status.OK, message).apply { keepCallback = true })
	}

	// Reload

	/**
	 * Loads the start page again (`recreatePlugins=false` keeps this plugin and its state). Verified like on iOS:
	 * done when a page finishes loading after it. If none did and the web view isn't loading anymore, the navigation was
	 * dropped and it's retried ([ReloadCheck]). A page that is still loading is waited for, not interrupted.
	 */
	private fun reloadStartPage(attempt: Int) {
		val url = launchUrl ?: return
		pendingReload = attempt
		startPageServedSinceReload = false
		Log.i(TAG, "Reloading $url")
		webView.loadUrlIntoView(url, false)
		checkReload(attempt, 0L)
	}

	private fun checkReload(attempt: Int, waitedMs: Long) {
		main.postDelayed({
			if (pendingReload != attempt) return@postDelayed
			val loading = ((webView.view as? android.webkit.WebView)?.progress ?: 100) < 100
			when (ReloadCheck.decide(attempt, waitedMs + ReloadCheck.INTERVAL_MS, loading)) {
				ReloadCheck.Decision.WAIT -> checkReload(attempt, waitedMs + ReloadCheck.INTERVAL_MS)
				ReloadCheck.Decision.RETRY -> {
					Log.w(TAG, "The reload didn't complete, retrying")
					reloadStartPage(attempt + 1)
				}
				ReloadCheck.Decision.GIVE_UP -> {
					// The new release is already served: the old page must not keep running on its files
					Log.w(TAG, "The reload didn't complete, loading the start page without waiting for it")
					pendingReload = null
					launchUrl?.let { webView.loadUrlIntoView(it, false) }
				}
			}
		}, ReloadCheck.INTERVAL_MS)
	}

	override fun onMessage(id: String, data: Any?): Any? {
		if (id == "onPageFinished" && startPageServedSinceReload) {
			pendingReload?.let { Log.i(TAG, "Reloaded (attempt $it)") }
			pendingReload = null
		}
		return null
	}

	// Serving

	override fun getPathHandler(): CordovaPluginPathHandler =
		CordovaPluginPathHandler(WebViewAssetLoader.PathHandler { path ->
			val snapshot = serving?.current ?: return@PathHandler null
			when (val decision = snapshot.decide(path, startPage)) {
				is ServeDecision.PassThrough -> null
				is ServeDecision.NotFound -> response(404, "Not Found", "text/plain", ByteArrayInputStream(ByteArray(0)))
				is ServeDecision.Serve -> {
					val file = File(snapshot.releaseDir, decision.path)
					if (!file.isFile) {
						response(404, "Not Found", "text/plain", ByteArrayInputStream(ByteArray(0)))
					} else {
						if (decision.path == startPage) startPageServedSinceReload = true
						val mimeType = MimeTypes.forPath(decision.path) { MimeTypeMap.getSingleton().getMimeTypeFromExtension(it) }
						response(200, "OK", mimeType, FileInputStream(file))
					}
				}
			}
		})

	private fun response(status: Int, reason: String, mimeType: String, data: InputStream) =
		WebResourceResponse(mimeType, null, status, reason, mapOf("Cache-Control" to "no-cache"), data)

	/** Nothing of this instance may run after the activity is gone (pending reload checks, delayed trash emptying). */
	override fun onDestroy() {
		main.removeCallbacksAndMessages(null)
		pendingReload = null
		eventCallback = null
	}

	companion object {
		private const val TAG = "HCP"
		private const val STORAGE_FOLDER = "web-updates"
	}
}
