plugins {
    id("com.android.application") version "8.8.2"
    id("org.jetbrains.kotlin.android") version "2.0.21"
    id("org.jetbrains.kotlin.plugin.compose") version "2.0.21"
    id("org.jetbrains.kotlin.kapt") version "2.0.21"
    id("com.google.dagger.hilt.android") version "2.52"
}

providers.gradleProperty("ipfeatBuildDir").orNull?.let { layout.buildDirectory.set(file(it)) }

android {
    namespace = "app.ipfeat.android"
    compileSdk = 35

    defaultConfig {
        applicationId = "app.ipfeat.android"
        minSdk = 29
        targetSdk = 35
        versionCode = 19
        versionName = "0.3.16"
        ndk.abiFilters.add("arm64-v8a")
    }

    sourceSets.named("main") {
        manifest.srcFile("AndroidManifest.xml")
        java.setSrcDirs(listOf("src"))
        providers.gradleProperty("ipfeatGenerated").orNull?.let { generated ->
            res.srcDir("$generated/res")
            jniLibs.srcDir("$generated/jniLibs")
            assets.srcDir("$generated/assets")
        }
    }

    buildFeatures.compose = true

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    packaging.jniLibs.useLegacyPackaging = true
}

kotlin {
    jvmToolchain(17)
}

kapt {
    correctErrorTypes = true
}

dependencies {
    implementation("androidx.activity:activity-compose:1.10.1")
    implementation(platform("androidx.compose:compose-bom:2025.03.01"))
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material:material-icons-core")
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.foundation:foundation")
    implementation("com.google.dagger:hilt-android:2.52")
    kapt("com.google.dagger:hilt-compiler:2.52")
}
