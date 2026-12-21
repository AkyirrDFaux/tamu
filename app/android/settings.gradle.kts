pluginManagement {
    val flutterSdkPath =
        run {
            val properties = java.util.Properties()
            file("local.properties").inputStream().use { properties.load(it) }
            val flutterSdkPath = properties.getProperty("flutter.sdk")
            require(flutterSdkPath != null) { "flutter.sdk not set in local.properties" }
            flutterSdkPath
        }

    includeBuild("$flutterSdkPath/packages/flutter_tools/gradle")

    repositories {
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}

plugins {
    id("dev.flutter.flutter-plugin-loader") version "1.0.0"
    id("com.android.application") version "9.3.1" apply false
    id("org.jetbrains.kotlin.android") version "2.4.20" apply false
}

// flutter_libserialport 0.6.0 ships an android/build.gradle written for Gradle 8 / AGP 8
// (jcenter(), AGP 8.7.0, Kotlin 2.0.0, removed DSL blocks), which cannot run under the
// Gradle 9 / AGP 9 toolchain Flutter 3.50.3 requires. Keep the plugin's own sources but
// build them from the checked-in shim directory beside this file; the plugin path is
// handed over as a Gradle extra property because the shim lives in this repository.
val flutterLibserialport = project(":flutter_libserialport")
gradle.extensions.extraProperties.set(
    "flutterLibserialportSrc",
    flutterLibserialport.projectDir.absolutePath,
)
flutterLibserialport.setProjectDir(file("flutter_libserialport_shim"))

include(":app")
