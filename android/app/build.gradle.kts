import com.android.build.gradle.internal.api.ApkVariantOutputImpl
import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android Gradle plugin.
    id("dev.flutter.flutter-gradle-plugin")
}

// Release signing credentials are never stored in the repository. They are read
// from android/key.properties (ignored by git), which CI generates from secrets.
// For F-Droid builds the signing configuration is removed by fdroidserver.
val keystorePropertiesFile = rootProject.file("key.properties")
val keystoreProperties = Properties()
if (keystorePropertiesFile.exists()) {
    keystorePropertiesFile.inputStream().use { keystoreProperties.load(it) }
}

android {
    namespace = "cc.poppi.scripta"
    compileSdk = 37
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "cc.poppi.scripta"
        minSdk = flutter.minSdkVersion
        targetSdk = 37
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        create("release") {
            if (keystorePropertiesFile.exists()) {
                keyAlias = keystoreProperties["keyAlias"] as String
                keyPassword = keystoreProperties["keyPassword"] as String
                storeFile = file(keystoreProperties["storeFile"] as String)
                storePassword = keystoreProperties["storePassword"] as String
            }
        }
    }

    buildTypes {
        release {
            // Never fall back to the debug key for a release build. If
            // key.properties is missing, the APK is left unsigned (F-Droid
            // removes this block and signs the APK itself).
            signingConfig = if (keystorePropertiesFile.exists()) {
                signingConfigs.getByName("release")
            } else {
                null
            }
        }
    }
}

// F-Droid ABI split: versionCode = base versionCode * 10 + ABI rank so that
// every APK of a new release outranks all APKs of the previous one.
// Universal APK/AAB builds have no ABI filter and keep the base versionCode.
val abiCodes = mapOf("armeabi-v7a" to 1, "arm64-v8a" to 2, "x86_64" to 3)
android.applicationVariants.configureEach {
    val variant = this
    variant.outputs.forEach { output ->
        val abiVersionCode = abiCodes[output.filters.find { it.filterType == "ABI" }?.identifier]
        if (abiVersionCode != null) {
            // flutter.versionCode is the pubspec base; variant.versionCode already
            // includes Flutter's per-ABI offset on Flutter 3.50.
            (output as ApkVariantOutputImpl).versionCodeOverride =
                flutter.versionCode * 10 + abiVersionCode
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}

// CI sets this to fail fast when a tagged release would be built without the
// release keystore. F-Droid does not set it, because it signs the APK itself.
if (System.getenv("SCRIPTA_REQUIRE_RELEASE_SIGNING") == "1") {
    gradle.taskGraph.whenReady {
        val wantsRelease = allTasks.any {
            it.name.contains("Release", ignoreCase = true) && it.project.name == "app"
        }
        if (wantsRelease && !keystorePropertiesFile.exists()) {
            throw GradleException(
                "Release build without signing credentials: create android/key.properties " +
                    "(storeFile, storePassword, keyAlias, keyPassword) or run the debug build."
            )
        }
    }
}

