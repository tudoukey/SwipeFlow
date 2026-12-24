import java.util.Properties

plugins {
    id("com.android.application")
    // AGP 9 provides Built-in Kotlin; the standalone Kotlin Gradle Plugin is not applied.
    id("dev.flutter.flutter-gradle-plugin")
    id("com.chaquo.python")
}

// Release signing (docs/Y-发布和运营/Y01-版本签名和发布). The owner's
// key.properties and keystore never enter Git. Without them a release build
// uses the fixed public test key in android/test-signing (see its README),
// so CI test builds keep one signature and can upgrade over each other; the
// per-runner debug key changed every build and broke upgrades.
val keystorePropertiesFile = rootProject.file("key.properties")
val keystoreProperties = Properties().apply {
    if (keystorePropertiesFile.exists()) {
        keystorePropertiesFile.inputStream().use(::load)
    }
}
val releaseStoreFile = keystoreProperties.getProperty("storeFile")?.let(::file)
val hasReleaseSigning = listOf("keyAlias", "keyPassword", "storePassword").all {
    !keystoreProperties.getProperty(it).isNullOrBlank()
} && releaseStoreFile?.isFile == true
val requireReleaseSigning =
    providers.gradleProperty("swipeWorld.requireReleaseSigning").orNull.toBoolean()
if (requireReleaseSigning && !hasReleaseSigning) {
    throw GradleException("Release signing is required but android/key.properties is incomplete.")
}

extensions.configure<com.android.build.api.dsl.ApplicationExtension> {
    namespace = "com.tudoukey.swipeflow"
    buildFeatures {
        buildConfig = true
    }
    // toolchain.env (android/build.gradle.kts).
    compileSdk = rootProject.extra["androidCompileSdk"] as Int
    compileSdkMinor = rootProject.extra["androidCompileSdkMinor"] as Int?
    ndkVersion = rootProject.extra["androidNdkVersion"] as String
    buildToolsVersion = rootProject.extra["androidBuildTools"] as String
    lint {
        checkReleaseBuilds = true
        abortOnError = true
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    defaultConfig {
        // SwipeFlow's own id (刷流自有版): installs beside upstream SwipeFlow, not over it.
        applicationId = "com.tudoukey.swipeflow"
        // 3.x's floor (its FFmpeg bundle needs API 26; M8 keeps that engine).
        minSdk = 26
        targetSdk = 37
        // versionCode scheme (monotonic, do not change): build number
        // plus a fixed per-ABI offset, mirroring what Flutter's
        // --split-per-abi used to add (armeabi-v7a +1000, arm64-v8a
        // +2000, x86_64 +4000). CI now builds each ABI separately
        // (Chaquopy abiFilters conflict with splits), which dropped
        // the offset: 6.1.6 arm64 shipped as 8020 but 6.1.7 as 6021,
        // so Android refused the "downgrade". Re-adding the offset
        // here keeps every ABI strictly increasing with build number.
        // If --split-per-abi ever returns, Flutter adds its own
        // offset, so ours must stay off to avoid double-counting.
        val abiVersionOffsets = mapOf(
            "armeabi-v7a" to 1000,
            "arm64-v8a" to 2000,
            "x86_64" to 4000,
        )
        val splitPerAbi = providers.gradleProperty("split-per-abi")
            .orNull.toBoolean()
        val abiOffset = if (splitPerAbi) 0 else abiVersionOffsets[
            providers.environmentVariable("SWIPE_ABI").orNull
        ] ?: 0
        versionCode = flutter.versionCode + abiOffset
        versionName = flutter.versionName
        manifestPlaceholders["appLabel"] = "刷流"
        // Chaquopy requires explicit abiFilters, which conflict with
        // Flutter's split-per-abi splits; CI builds each ABI with
        // --target-platform instead. Python 3.11 keeps armeabi-v7a.
        ndk {
            // CI sets SWIPE_ABI per build so each APK carries only its
            // own native libs (all three would nearly double size).
            val onlyAbi = providers.environmentVariable("SWIPE_ABI").orNull
                ?.takeIf { it.isNotBlank() }
            // Clear first: the Flutter plugin pre-populates all ABIs,
            // and appending would keep every ABI in every APK.
            abiFilters.clear()
            abiFilters += if (onlyAbi != null) listOf(onlyAbi)
            else listOf("arm64-v8a", "armeabi-v7a", "x86_64")
        }
    }

    signingConfigs {
        if (hasReleaseSigning) {
            create("release") {
                keyAlias = keystoreProperties.getProperty("keyAlias")
                keyPassword = keystoreProperties.getProperty("keyPassword")
                storeFile = releaseStoreFile
                storePassword = keystoreProperties.getProperty("storePassword")
            }
        }
        // Fixed public test signing (android/test-signing/README.md). The
        // passwords are public by design; this key proves nothing.
        create("test") {
            keyAlias = "swipeflow-test"
            keyPassword = "swipeflow-test"
            storeFile = rootProject.file("test-signing/swipeflow-test.jks")
            storePassword = "swipeflow-test"
        }
    }

    buildTypes {
        release {
            signingConfig = if (hasReleaseSigning) {
                signingConfigs.getByName("release")
            } else {
                logger.warn("Release key not configured; signing with the fixed public test key.")
                signingConfigs.getByName("test")
            }
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                file("proguard-rules.pro"),
            )
        }
        // Development builds live next to the release install and never
        // touch it or its data: own id, own name.
        debug {
            applicationIdSuffix = ".dev"
            manifestPlaceholders["appLabel"] = "刷流 dev"
            isMinifyEnabled = false
            isShrinkResources = false
        }
        maybeCreate("profile").apply {
            applicationIdSuffix = ".dev"
            manifestPlaceholders["appLabel"] = "刷流 dev"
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

// "开播提醒" after the app is frozen or cleared (O01.2).
dependencies {
    implementation("androidx.work:work-runtime-ktx:2.12.0")
    // Match the existing WebView plugin; isolate visitor storage with MULTI_PROFILE.
    implementation("androidx.webkit:webkit:1.18.0")
    // TVBox type-3 JAR spider host: spiders link against okhttp/gson/jsoup
    // (the catvod runtime surface), so the app provides them.
    implementation("com.squareup.okhttp3:okhttp:4.12.0")
    implementation("com.google.code.gson:gson:2.11.0")
    implementation("com.google.guava:guava:33.3.1-android")
    implementation("org.jsoup:jsoup:1.18.1")
    // TVBox type-3 JS spider host: drpy/catvod scripts run in QuickJS
    // (dokar3/quickjs-kt, Apache-2.0; QuickJS itself MIT).
    implementation("io.github.dokar3:quickjs-kt:1.1.3")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.11.0")
}

// Flutter's build tasks use Project at execution time; keep them out of the
// configuration cache (same as 3.x).
tasks.matching {
    it.name.contains("flutter", ignoreCase = true) || it.name.startsWith("assemble")
}.configureEach {
    notCompatibleWithConfigurationCache(
        "Flutter Gradle tasks are not yet compatible with AGP Built-in Kotlin state",
    )
}

// TVBox type-3 PY spider host (Chaquopy 17.2.0, MIT). Python 3.11 is
// the newest line that still ships armeabi-v7a, so all three split
// APKs carry a working interpreter. pip packages are the ones PY
// spiders commonly import; the build machine needs Python 3.11
// (CI sets it up; see .github/workflows/android-build.yml).
chaquopy {
    defaultConfig {
        version = "3.11"
        pip {
            install("requests")
            install("beautifulsoup4")
            install("lxml")
            install("pycryptodome")
        }
    }
}
