// swift-tools-version:5.9
// Only for the unit tests of the platform-independent iOS core (`swift test`).
// Cordova doesn't use this file: plugin.xml adds the sources to the app directly.
import PackageDescription

let package = Package(
	name: "HotCodePushCore",
	platforms: [.macOS(.v13), .iOS(.v15)],
	targets: [
		.target(name: "HotCodePushCore", path: "src/ios/Core"),
		.testTarget(name: "HotCodePushCoreTests", dependencies: ["HotCodePushCore"], path: "tests/ios"),
	]
)
