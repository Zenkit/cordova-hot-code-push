# Cordova Hot Code Push

Updates the web content of a Cordova app from a server without a store release.

Version 2 is a rewrite of the [nordnet plugin](https://github.com/nordnet/cordova-hot-code-push) for current Cordova:
the app is served through the platform's app scheme (iOS `app://<hostname>`, Android `https://localhost`) instead of `file://`.

- iOS: cordova-ios 8+, served through `CDVPluginSchemeHandler`.
- Android: cordova-android 15+, served through the WebView asset loader (`CordovaPlugin.getPathHandler`).

## How it works

The app starts from the web content bundled with it. `fetchUpdate` downloads a newer release next to it,
`installUpdate` switches to it and reloads the page.

- The server provides `chcp.json` (`{"content_url": "…", "release": "…"}`) and `<content_url>/chcp.manifest`
  (`[{"file": "…", "hash": "<md5>"}]`) plus the files. Both files are also part of the bundled www.
- Only files whose hash changed are downloaded; unchanged files are copied from the current release.
- A release is built in a staging folder, every file is verified (MD5) and flushed to disk, then the folder is
  renamed into place. Only then does the state switch to it. A crash at any point leaves the previous release in use.
- Only files listed in the active release's manifest are served by the plugin. Everything else (`cordova.js`,
  `cordova_plugins.js`, `plugins/`, native file URLs) is served by Cordova from the bundle, so it always matches the
  native code.
- A store update or reinstall with a different bundled release drops downloaded releases: the bundle wins.

Files on the device: iOS `Library/Application Support/web-updates/`, Android `noBackupFilesDir/web-updates/`.

## Configuration

In the app's `config.xml`:

```xml
<chcp>
	<config-file url="https://example.com/www/chcp.json" />
</chcp>

<platform name="ios">
	<!-- Optional: a host on the same site as your API, so the WebView sends its cookies to the API -->
	<preference name="scheme" value="app" />
	<preference name="hostname" value="app.example.com" />
</platform>
```

Android must not use `AndroidInsecureFileModeEnabled` (file mode). Keep the Android `hostname` at `localhost` unless no
real server uses that host: the asset loader answers every request to it.

## JavaScript API

```js
chcp.isUpdateAvailableForInstallation((error, data) => {}); // data: {readyToInstallVersion, currentVersion}
chcp.fetchUpdate((error, data) => {}); // data: {config: {release, content_url}}
chcp.installUpdate(error => {}); // reloads the page on success
chcp.getVersionInfo((error, data) => {}); // {currentWebVersion, readyToInstallWebVersion, appVersion, buildVersion}
```

Errors are `{code, description}` with the codes in `chcp.error` (same numbers as 1.x). Document events:
`chcp_updateIsReadyToInstall`, `chcp_updateLoadFailed`, `chcp_updateInstallFailed` (`event.detail.error`).

Typical use: on `deviceready`, install a downloaded release if there is one (cold start), otherwise fetch in the
background; on `resume`, only fetch.

## Security

Release builds only accept `https` for the config URL and `content_url`: the MD5 hashes come over the same connection
as the files, so they protect against broken downloads, not against a network that rewrites them. Debug builds also
accept `http` (for the fake update server in the tests).

## Limitations

- **No rollback when a release doesn't boot.** A release with broken JavaScript passes the hash check and stays
  active. Since the app's JavaScript triggers `fetchUpdate`, such a release can't download its own fix; a store update
  or a reinstall goes back to the bundled release. Test every release in the app before deploying it.
- **No ordering of releases.** Releases are only compared for equality, so the plugin installs whatever release the
  server announces, even one older than the app's bundle. Keep the server's release at least as new as the newest
  store build.

## Upgrading from 1.x

- The app moves from `file://` to the app scheme, so the WebView's storage starts empty (users log in again).
  The plugin removes the 1.x copies of the web content, its preferences and the web storage of the old `file://` origin
  once at the first start. On Android the old origin's IndexedDB is removed; WebView keeps listing the origin afterwards,
  so its localStorage (a few KB) may stay.
- Removed: automatic download/install, `chcp.configure`, `chcp.requestApplicationUpdate`, the other events,
  `min_native_interface`, the `cordova-hcp` CLI and build hooks.

## Development

```sh
npm install
npm test             # JS + Swift core (swift test) + Kotlin core (gradle, JDK 21)
npm run lint && npm run format:check
```

End-to-end tests run the real app against a fake update server:

```sh
node tests/fixtures/make-release.js --from <app www> --out <dir>/B --release B --content-url http://127.0.0.1:8787/releases/B
node tests/server/server.js --root <dir> --port 8787 --release B
# iOS simulator:     xcrun simctl launch <udid> <app id> -chcpConfigUrl http://127.0.0.1:8787/chcp.json
# Android emulator:  tests/e2e/android-allow-test-server.sh <app>/platforms/android
#                    adb reverse tcp:8787 tcp:8787
#                    adb shell am start -n <app id>/.MainActivity --es chcpConfigUrl http://127.0.0.1:8787/chcp.json
```

The config URL override only works in debug builds.

## License

MIT, originally by Nikolay Demyankov for Nordnet Bank AB.
