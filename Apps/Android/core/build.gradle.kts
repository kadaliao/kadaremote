plugins {
    alias(libs.plugins.kotlin.jvm)
    alias(libs.plugins.kotlin.serialization)
}

// The protocol and everything else that needs no Android: tested on the computer, also against a real host.
java {
    sourceCompatibility = JavaVersion.VERSION_17
    targetCompatibility = JavaVersion.VERSION_17
}

kotlin {
    compilerOptions { jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17) }
}

dependencies {
    api(libs.coroutines.core)
    implementation(libs.serialization.json)
    implementation(libs.bouncycastle)
    testImplementation(libs.junit)
}

tasks.test {
    // Set by scripts/android-host-test.sh; without them the tests that need a host are skipped.
    listOf("KADA_ADDRESS", "KADA_CODE", "KADA_LINK", "KADA_OUT").forEach { name -> inputs.property(name, providers.environmentVariable(name).orElse("")) }
    testLogging { events("failed", "skipped"); showStandardStreams = true; exceptionFormat = org.gradle.api.tasks.testing.logging.TestExceptionFormat.FULL }
}
