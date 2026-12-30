plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.plugin.compose")
}

val nativeLibsRoot = providers.gradleProperty("NEGATIVES_LIBS_DIR")
    .orElse(providers.environmentVariable("NEGATIVES_LIBS_DIR"))
    .orElse(layout.projectDirectory.dir("../../native/android-libs").asFile.absolutePath)

val minipcAddress = providers.gradleProperty("NEGATIVES_MINIPC")
    .orElse(providers.environmentVariable("NEGATIVES_MINIPC"))
    .orElse("")

val appVersionCode = providers.gradleProperty("NEGATIVES_VERSION_CODE")
    .orElse(providers.environmentVariable("NEGATIVES_VERSION_CODE"))
    .map { it.toIntOrNull() ?: 3901 }
    .orElse(3901)

android {
    namespace = "local.lrhost.negatives"
    compileSdk {
        version = release(37) {
            minorApiLevel = 2
        }
    }

    defaultConfig {
        applicationId = "local.lrhost.negatives"
        minSdk = 31
        targetSdk = 37
        versionCode = appVersionCode.get()
        versionName = "3.9.1"

        buildConfigField("String", "DEFAULT_MINIPC", "\"${minipcAddress.get().replace("\"", "\\\"")}\"")

        ndk {
            abiFilters += listOf(providers.gradleProperty("NEGATIVES_ABI").orElse("arm64-v8a").get()) // x86_64 only for the emulator test
        }
        externalNativeBuild {
            cmake {
                arguments += listOf(
                    "-DNEGATIVES_LIBS_ROOT=${nativeLibsRoot.get()}",
                    "-DANDROID_STL=c++_static",
                    "-DANDROID_SUPPORT_FLEXIBLE_PAGE_SIZES=ON"
                )
            }
        }
    }

    val ksFile = providers.environmentVariable("ANDROID_KEYSTORE_PATH").orNull
    val ksPass = providers.environmentVariable("ANDROID_KEYSTORE_PASSWORD").orNull
    val ksAlias = providers.environmentVariable("ANDROID_KEY_ALIAS").orNull
    val ksKeyPass = providers.environmentVariable("ANDROID_KEY_PASSWORD").orNull

    signingConfigs {
        if (!ksFile.isNullOrBlank() && file(ksFile).exists()) {
            create("release") {
                storeFile = file(ksFile)
                storePassword = ksPass
                keyAlias = ksAlias
                keyPassword = ksKeyPass
            }
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = false
            isShrinkResources = false
            signingConfig = signingConfigs.findByName("release") ?: signingConfigs.getByName("debug")
        }
        debug {
            isDebuggable = true
        }
    }

    buildFeatures {
        compose = true
        buildConfig = true
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    externalNativeBuild {
        cmake {
            path = file("src/main/cpp/CMakeLists.txt")
            version = "3.22.1"
        }
    }

    // read straight from the package, so it must not be compressed there
    androidResources {
        noCompress += "bin"
    }

    packaging {
        jniLibs {
            // Required for Android 15-17 16 KB ELF page alignment (uncompressed aligned .so)
            useLegacyPackaging = false
        }
        resources {
            excludes += setOf("META-INF/LICENSE*", "META-INF/NOTICE*")
        }
    }

    sourceSets {
        getByName("main") {
            assets.srcDirs("src/main/assets")
        }
    }
}

val syncLuaAndLicenses = tasks.register<Copy>("syncLuaAndLicenses") {
    from(layout.projectDirectory.dir("../../web")) {
        include("host.lua", "lrsdk.lua")
    }
    from(layout.projectDirectory.dir("../..")) {
        include("licenses/**")
    }
    // which way is up: tools/get_orient.sh fetches it
    from(layout.projectDirectory.dir("../../native")) {
        include("orient.bin")
    }
    into(layout.projectDirectory.dir("src/main/assets"))
}

tasks.named("preBuild").configure {
    dependsOn(syncLuaAndLicenses)
}

dependencies {
    implementation(platform("androidx.compose:compose-bom:2026.12.00"))
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.ui:ui-graphics")
    implementation("androidx.compose.foundation:foundation")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material:material-icons-extended")
    implementation("androidx.activity:activity-compose:1.13.1")
    implementation("androidx.core:core-ktx:1.20.0")
    implementation("androidx.lifecycle:lifecycle-runtime-ktx:2.11.1")
    implementation("androidx.lifecycle:lifecycle-runtime-compose:2.11.1")
    implementation("androidx.exifinterface:exifinterface:1.4.2")
    implementation("androidx.documentfile:documentfile:1.1.0")
    implementation("com.squareup.okhttp3:okhttp:5.5.1")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.11.0")

    testImplementation("junit:junit:4.13.2")
    testImplementation("org.json:json:20250107")
}
