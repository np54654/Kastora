# Release builds are shrunk by default. libwebrtc's native code looks these classes and
# methods up by name, and the library ships no keep rules of its own.
-keep class org.webrtc.** { *; }
-keep class org.jni_zero.** { *; }
# Referenced by JniZero but not packaged in the library; the debug build runs without it.
-dontwarn org.jni_zero.JniZeroJni
