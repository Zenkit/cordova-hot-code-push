#!/bin/sh
# Lets a debug build of a Cordova Android app talk plain HTTP to the fake update server (tests/server) and rebuilds it.
# Changes only the generated platform project (app/src/debug, a debug-only source set), never the app's sources.
#
#   tests/e2e/android-allow-test-server.sh <app>/platforms/android
#
# Then: adb reverse tcp:8787 tcp:8787
#       adb shell am start -n <package>/.MainActivity --es chcpConfigUrl http://127.0.0.1:8787/chcp.json
set -eu
PROJECT=${1:?usage: android-allow-test-server.sh <platforms/android>}
DEBUG="$PROJECT/app/src/debug"
mkdir -p "$DEBUG/res/xml"
cat > "$DEBUG/res/xml/hcp_test_network_security_config.xml" <<'XML'
<?xml version="1.0" encoding="utf-8"?>
<network-security-config>
	<domain-config cleartextTrafficPermitted="true">
		<domain includeSubdomains="false">127.0.0.1</domain>
		<domain includeSubdomains="false">localhost</domain>
		<domain includeSubdomains="false">10.0.2.2</domain>
	</domain-config>
</network-security-config>
XML
cat > "$DEBUG/AndroidManifest.xml" <<'XML'
<?xml version="1.0" encoding="utf-8"?>
<manifest xmlns:android="http://schemas.android.com/apk/res/android">
	<application android:networkSecurityConfig="@xml/hcp_test_network_security_config" />
</manifest>
XML
cd "$PROJECT" && ./gradlew --console=plain -q assembleDebug
echo "built $PROJECT/app/build/outputs/apk/debug/app-debug.apk"
