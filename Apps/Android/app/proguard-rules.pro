# Names of these end up on the wire.
-keepclassmembers enum com.kadaliao.kadaremote.core.** { *; }
# Termux refers to its own service classes only in code this app does not reach.
-dontwarn com.termux.**
