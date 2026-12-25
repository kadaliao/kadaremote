import java.util.Properties

plugins {
    alias(libs.plugins.android.application)
    alias(libs.plugins.kotlin.compose)
}

// Release signing comes from keystore.properties, which stays out of git;
// without it, release builds are signed with the debug key.
val keystore = Properties().apply {
    rootProject.file("keystore.properties").takeIf { it.exists() }?.inputStream()?.use { load(it) }
}

// The apps of all systems carry the same version.
val apps = providers.fileContents(rootProject.layout.projectDirectory.file("../../project.yml")).asText.get()
fun setting(name: String) = Regex("$name: \"([^\"]+)\"").find(apps)!!.groupValues[1]

android {
    namespace = "com.kadaliao.kadaremote"
    compileSdk = 37

    defaultConfig {
        applicationId = "com.kadaliao.kadaremote"
        // Android 10: files go to the Downloads folder without a permission.
        minSdk = 29
        // From 37 on, reaching a computer on the same network takes a permission.
        targetSdk = 36
        versionCode = setting("CURRENT_PROJECT_VERSION").toInt()
        versionName = setting("MARKETING_VERSION")
    }

    signingConfigs {
        if (keystore.isNotEmpty()) {
            create("release") {
                storeFile = rootProject.file(keystore.getProperty("storeFile"))
                storePassword = keystore.getProperty("storePassword")
                keyAlias = keystore.getProperty("keyAlias")
                keyPassword = keystore.getProperty("keyPassword")
            }
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
            signingConfig = signingConfigs.findByName("release") ?: signingConfigs.getByName("debug")
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    buildFeatures { compose = true }

    packaging {
        // Starts shells on this device; the ones shown here run on the computer.
        jniLibs.excludes += "**/libtermux.so"
        resources.excludes += listOf("META-INF/versions/**", "META-INF/{AL2.0,LGPL2.1}", "org/bouncycastle/**")
    }
}

dependencies {
    implementation(project(":core"))
    implementation(libs.androidx.core)
    implementation(libs.androidx.activity.compose)
    implementation(libs.androidx.lifecycle.runtime.compose)
    implementation(platform(libs.compose.bom))
    implementation(libs.compose.ui)
    implementation(libs.compose.foundation)
    implementation(libs.compose.material3)
    implementation(libs.compose.icons)
    implementation(libs.camera.camera2)
    implementation(libs.camera.lifecycle)
    implementation(libs.camera.view)
    implementation(libs.coroutines.android)
    implementation(libs.zxing)
    implementation(libs.termux.view)
}
