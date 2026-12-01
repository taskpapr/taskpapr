plugins {
    id("com.android.application") version "9.5.0" apply false
    // Compose compiler for the Glance widget. Its version must equal the
    // Kotlin version AGP 9.5 compiles with (built-in Kotlin, 2.2.10).
    id("org.jetbrains.kotlin.plugin.compose") version "2.2.10" apply false
}
