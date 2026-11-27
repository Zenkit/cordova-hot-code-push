plugins {
	kotlin("jvm") version "2.1.21"
}

kotlin {
	jvmToolchain(21)
}

sourceSets {
	main { kotlin.srcDir("../../src/android/core") }
}

dependencies {
	// Part of Android, needed on the JVM
	implementation("org.json:json:20250517")
	testImplementation(kotlin("test"))
	testImplementation("org.junit.jupiter:junit-jupiter:5.13.4")
	testRuntimeOnly("org.junit.platform:junit-platform-launcher")
}

tasks.test {
	useJUnitPlatform()
	testLogging { events("passed", "failed", "skipped"); exceptionFormat = org.gradle.api.tasks.testing.logging.TestExceptionFormat.FULL }
}
