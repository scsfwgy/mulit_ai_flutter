import java.io.File
import java.net.URI
import java.security.MessageDigest
import java.util.Properties
import java.util.Base64

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
    id("com.google.gms.google-services")
}

val signingProfile = System.getenv("AI_LINK_SIGNING_PROFILE") ?: "release"
val distributionChannel = providers.gradleProperty("dart-defines").orNull
    ?.split(",")
    ?.map { String(Base64.getDecoder().decode(it), Charsets.UTF_8) }
    ?.firstOrNull { it.startsWith("APP_CHANNEL=") }
    ?.substringAfter("=")
val umengChannel = if (distributionChannel in listOf("google_play", "googleplay")) "googleplay" else "official"
require(signingProfile == "release" || signingProfile == "test") {
    "AI_LINK_SIGNING_PROFILE must be release or test"
}

// The downloaded configuration registers only the production AI Link package.
// Debug/Profile and --test builds must neither require that client nor send
// development usage to the production Analytics stream.
tasks.matching {
    it.name.startsWith("process") && it.name.endsWith("GoogleServices") &&
        (signingProfile == "test" || it.name != "processReleaseGoogleServices")
}.configureEach { enabled = false }
val signingConfigFile = if (signingProfile == "test") "key.test.properties" else "key.properties"
val releaseProperties = Properties().apply {
    val config = rootProject.file(signingConfigFile)
    if (config.isFile) config.inputStream().use(::load)
}
val releaseCredentials = listOf("storeFile", "storePassword", "keyAlias", "keyPassword")
    .all { !releaseProperties.getProperty(it).isNullOrBlank() }
val releaseRequested = gradle.startParameter.taskNames.any { it.contains("Release", ignoreCase = true) }
if (releaseRequested && !releaseCredentials) {
    error("$signingProfile signing requires android/$signingConfigFile (see its .example file)")
}

// Development and distributed test builds share a certificate so they can
// update each other and communicate across phone and watch installations.
val testProperties = Properties().apply {
    val config = rootProject.file("key.test.properties")
    if (config.isFile) config.inputStream().use(::load)
}
val testCredentials = listOf("storeFile", "storePassword", "keyAlias", "keyPassword")
    .all { !testProperties.getProperty(it).isNullOrBlank() }
if (gradle.startParameter.taskNames.any { it.contains("Debug", ignoreCase = true) } && !testCredentials) {
    error("Debug signing requires android/key.test.properties (see its .example file)")
}

android {
    buildFeatures { buildConfig = true }
    namespace = "com.maxhall.ailink"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    sourceSets {
        getByName("main") {
            assets.directories.add("../../ios/Runner/RecordingModels")
        }
    }

    defaultConfig {
        buildConfigField("String", "UMENG_CHANNEL", "\"$umengChannel\"")
        applicationId = "com.maxhall.ailink"
        manifestPlaceholders["appLabel"] = "AI Link"
        manifestPlaceholders["firebaseAnalyticsDeactivated"] = signingProfile == "test"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (testCredentials) create("test") {
            storeFile = rootProject.file(testProperties.getProperty("storeFile"))
            storePassword = testProperties.getProperty("storePassword")
            keyAlias = testProperties.getProperty("keyAlias")
            keyPassword = testProperties.getProperty("keyPassword")
        }
        if (releaseCredentials) create("release") {
            storeFile = rootProject.file(releaseProperties.getProperty("storeFile"))
            storePassword = releaseProperties.getProperty("storePassword")
            keyAlias = releaseProperties.getProperty("keyAlias")
            keyPassword = releaseProperties.getProperty("keyPassword")
        }
    }

    buildTypes {
        matching { it.name != "release" }.configureEach {
            manifestPlaceholders["firebaseAnalyticsDeactivated"] = true
        }
        debug {
            applicationIdSuffix = ".debug"
            manifestPlaceholders["appLabel"] = "AI Link Debug"
            if (testCredentials) signingConfig = signingConfigs.getByName("test")
        }
        release {
            if (signingProfile == "test") {
                applicationIdSuffix = ".debug"
                manifestPlaceholders["appLabel"] = "AI Link Debug"
            }
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
            if (releaseCredentials) signingConfig = signingConfigs.getByName("release")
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

val sherpaAarFile = file("libs/sherpa-onnx-static-link-onnxruntime-2.0.3.aar")
val sherpaAarSha256 = "7744a3a8f08f017d59c2d8ed8d9b700345561f5abe9f4e06dc6eaef3a0b977b4"
val sherpaAarUrl = "https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.3/sherpa-onnx-static-link-onnxruntime-2.0.3.aar"

fun sha256Hex(target: File): String {
    val digest = MessageDigest.getInstance("SHA-256")
    target.inputStream().use { input ->
        val buffer = ByteArray(65536)
        while (true) {
            val read = input.read(buffer)
            if (read <= 0) break
            digest.update(buffer, 0, read)
        }
    }
    return digest.digest().joinToString("") { "%02x".format(it) }
}

if (!sherpaAarFile.isFile || sha256Hex(sherpaAarFile) != sherpaAarSha256) {
    sherpaAarFile.parentFile.mkdirs()
    val partial = file("libs/sherpa-onnx-static-link-onnxruntime-2.0.3.aar.part")
    URI(sherpaAarUrl).toURL().openStream().use { input ->
        partial.outputStream().use { output -> input.copyTo(output) }
    }
    val actual = sha256Hex(partial)
    require(actual == sherpaAarSha256) {
        "Sherpa-ONNX AAR checksum mismatch: expected $sherpaAarSha256, got $actual"
    }
    if (sherpaAarFile.exists()) sherpaAarFile.delete()
    check(partial.renameTo(sherpaAarFile)) { "Failed to stage Sherpa-ONNX AAR" }
}

dependencies {
    implementation(files(sherpaAarFile))
    implementation("androidx.activity:activity:1.13.0")
    implementation(platform("com.google.firebase:firebase-bom:34.19.0"))
    implementation("com.google.firebase:firebase-analytics")
    implementation("com.google.android.gms:play-services-wearable:20.0.1")
    implementation("androidx.wear:wear-remote-interactions:1.2.0")
    implementation("androidx.work:work-runtime-ktx:2.11.2")
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.json:json:20240303")
}
