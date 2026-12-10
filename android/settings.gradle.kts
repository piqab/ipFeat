pluginManagement {
    repositories {
        google()
        mavenCentral()
        gradlePluginPortal()
    }
    resolutionStrategy {
        eachPlugin {
            val coordinates = when (requested.id.id) {
                "com.android.application" -> "com.android.tools.build:gradle"
                "org.jetbrains.kotlin.android", "org.jetbrains.kotlin.kapt" -> "org.jetbrains.kotlin:kotlin-gradle-plugin"
                "org.jetbrains.kotlin.plugin.compose" -> "org.jetbrains.kotlin:compose-compiler-gradle-plugin"
                "com.google.dagger.hilt.android" -> "com.google.dagger:hilt-android-gradle-plugin"
                else -> null
            }
            if (coordinates != null) useModule("$coordinates:${requested.version}")
        }
    }
}

dependencyResolutionManagement {
    repositories {
        google()
        mavenCentral()
    }
}

rootProject.name = "ipfeat-android"
