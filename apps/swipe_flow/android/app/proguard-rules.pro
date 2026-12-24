# Flutter wrapper
-keep class io.flutter.app.** { *; }
-keep class io.flutter.plugin.** { *; }
-keep class io.flutter.util.** { *; }
-keep class io.flutter.view.** { *; }
-keep class io.flutter.** { *; }
-keep class io.flutter.plugins.** { *; }
-dontwarn com.google.android.play.core.splitcompat.SplitCompatApplication
-dontwarn com.google.android.play.core.splitinstall.**
-dontwarn com.google.android.play.core.tasks.**
-dontwarn android.view.Choreographer$VsyncCallback

# TVBox JAR spiders are loaded by DexClassLoader and link against these
# catvod API stubs by name; keep them unobfuscated.
-keep class com.github.catvod.** { *; }
-keep class okhttp3.** { *; }
-keep class okio.** { *; }
-keep class com.google.gson.** { *; }
-keep class org.jsoup.** { *; }
-dontwarn okhttp3.**
-dontwarn okio.**
-dontwarn org.jsoup.**
-dontwarn com.google.common.**
-dontwarn com.google.errorprone.annotations.**
-dontwarn javax.annotation.**

# QuickJS JS spider host (dokar3/quickjs-kt): JNI entry points.
-keep class com.dokar.quickjs.** { *; }
-dontwarn com.dokar.quickjs.**

# Chaquopy PY spider host: JNI entry points and Python/Java bridge.
-keep class com.chaquo.python.** { *; }
-dontwarn com.chaquo.python.**
