# R8 rules for LensBridge release builds (picked up by the Flutter Gradle plugin).

# The Rust library exports Java_com_tekskillz_lensbridge_NativeMediaBridge_<method> symbols, so
# the class and its native methods must keep exactly these names. The default rules happen to
# cover this today; keep it explicit so a rule change cannot turn every frame into an
# UnsatisfiedLinkError.
-keep class com.tekskillz.lensbridge.NativeMediaBridge {
    native <methods>;
}
