import java.util.Base64
import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// The Play build (flutter build ... --dart-define=STORE=play) keeps the
// published id. Every other Android build, such as the sideloaded one from
// the home app store, is "SSH Sync Dev" with its own id, so both can be
// installed on one phone. Flutter hands the dart-defines to Gradle base64
// encoded and comma separated.
val dartDefines = (project.findProperty("dart-defines") as String?)
    ?.split(",")
    ?.filter { it.isNotEmpty() }
    ?.map { String(Base64.getDecoder().decode(it), Charsets.UTF_8) }
    ?: emptyList()
val playBuild = "STORE=play" in dartDefines

android {
    namespace = "dev.sshsync.sshsync"
    // Google Play requires new apps and updates to target API 36 (Android 16)
    // from 31 August 2026.
    compileSdk = maxOf(flutter.compileSdkVersion, 36)
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = if (playBuild) "dev.sshsync.sshsync" else "dev.sshsync.sshsync.dev"
        manifestPlaceholders["appLabel"] = if (playBuild) "SSH Sync" else "SSH Sync Dev"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = maxOf(flutter.minSdkVersion, 28)
        targetSdk = 36
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    // Release signing: put key.properties (storeFile, storePassword, keyAlias,
    // keyPassword) next to this folder's parent. Without it the build is
    // signed with the debug key, which is fine for trying it out but changes
    // per machine, so updates will not install over each other.
    val keyProps = Properties().apply {
        val f = rootProject.file("key.properties")
        if (f.exists()) f.inputStream().use { stream -> load(stream) }
    }
    signingConfigs {
        if (keyProps.containsKey("storeFile")) {
            create("release") {
                storeFile = rootProject.file(keyProps.getProperty("storeFile"))
                storePassword = keyProps.getProperty("storePassword")
                keyAlias = keyProps.getProperty("keyAlias")
                keyPassword = keyProps.getProperty("keyPassword")
            }
        }
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.findByName("release") ?: signingConfigs.getByName("debug")
        }
    }

    // The release build's lint pass crashes inside lint itself while parsing
    // the camera plugin's Java doc comments (NoSuchMethodError in
    // JavaDocParser, a lint bug, not a finding). Keep lint out of the
    // release build; run it on its own with `gradlew :app:lintRelease`.
    lint {
        checkReleaseBuilds = false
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
