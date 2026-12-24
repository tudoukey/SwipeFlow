package com.tudoukey.swipeflow

import android.content.Context
import com.github.catvod.Runtime
import com.github.catvod.crawler.Spider
import com.github.catvod.net.Net
import com.github.catvod.net.TvBoxNetConfig
import com.github.catvod.utils.Asset
import com.github.catvod.utils.Local
import com.github.catvod.utils.Path
import com.github.catvod.utils.Prefers
import dalvik.system.DexClassLoader
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import okhttp3.OkHttpClient
import okhttp3.Request
import org.json.JSONObject
import java.io.File
import java.security.MessageDigest
import java.io.PrintWriter
import java.io.StringWriter
import java.lang.reflect.Method
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.Executors
import java.util.concurrent.Future
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException

/**
 * TVBox type-3 JAR spider host, the TVBoxOSC/FongMi approach
 * reimplemented: download the config's spider JAR, load it with
 * DexClassLoader against the catvod API stubs the app ships, and call
 * the spider's home/category/detail/search/player methods, which
 * return the same JSON shape CMS/T4 sites return.
 *
 * Only JARs from the user's own subscription config are loaded, on
 * their explicit site selection.
 */
class TvBoxSpiderPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {

    private var channel: MethodChannel? = null
    private var context: Context? = null
    // Spider code runs on one dedicated background thread with a
    // Looper: spiders create Handlers/WebViews and must never run on
    // (or crash) the main thread.
    private val executor = Executors.newSingleThreadExecutor { runnable ->
        Thread({
            android.os.Looper.prepare()
            runnable.run()
        }, "tvbox-spider").apply { isDaemon = true }
    }
    private val spiders = mutableMapOf<String, Spider>()
    private val jsSpiders = mutableMapOf<String, TvBoxJsSpider>()
    private val pySpiders = mutableMapOf<String, TvBoxPySpider>()

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        Runtime.init(binding.applicationContext)
        Prefers.init(binding.applicationContext)
        Path.init(binding.applicationContext)
        Asset.init(binding.applicationContext)
        TvBoxLocalProxyServer.logger = { what, error -> logCrash(what, error) }
        installCrashGuard(binding.applicationContext)
        channel = MethodChannel(binding.binaryMessenger, CHANNEL).also {
            it.setMethodCallHandler(this)
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        synchronized(spiders) {
            spiders.values.forEach { runCatching { it.destroy() } }
            spiders.clear()
            jsSpiders.values.forEach { runCatching { it.destroy() } }
            jsSpiders.clear()
            pySpiders.values.forEach { runCatching { it.destroy() } }
            pySpiders.clear()
        }
        TvBoxWebSniffer.cancelAll()
        TvBoxLocalProxyServer.logger = null
        TvBoxLocalProxyServer.clearRegistrations()
        TvBoxLocalProxyServer.stop()
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "log" -> {
                result.success(readLog())
                return
            }
            "netConfig" -> {
                val json = (call.arguments as? Map<*, *>)?.get("json") as? String ?: ""
                TvBoxNetConfig.update(json)
                result.success(null)
                return
            }
            "clearLog" -> {
                runCatching { logFile()?.delete() }
                result.success(null)
                return
            }
            "sniff" -> {
                val sniffArgs = call.arguments as? Map<*, *> ?: emptyMap<Any, Any>()
                val url = sniffArgs["url"] as? String ?: ""
                val rawHeaders = sniffArgs["headers"] as? Map<*, *> ?: emptyMap<Any, Any>()
                val headers = LinkedHashMap<String, String>()
                for (entry in rawHeaders.entries) {
                    val key = entry.key?.toString()?.trim() ?: ""
                    val value = entry.value?.toString() ?: ""
                    if (key.isNotEmpty() && value.isNotBlank()) headers[key] = value
                }
                val timeoutMs = when (val raw = sniffArgs["timeoutMs"]) {
                    is Number -> raw.toLong()
                    is String -> raw.toLongOrNull() ?: 15_000L
                    else -> 15_000L
                }.coerceIn(1_000L, 60_000L)
                val ctx = context
                if (ctx == null) {
                    result.success(
                        mapOf(
                            "url" to "",
                            "headers" to emptyMap<String, String>(),
                            "message" to "嗅探不可用（缺少上下文）",
                        ),
                    )
                    return
                }
                TvBoxWebSniffer.sniff(ctx, url, headers, timeoutMs) { res ->
                    runCatching { result.success(res) }
                        .onFailure { logCrash("sniff 回调失败", it) }
                }
                return
            }
            "call" -> Unit
            else -> {
                result.notImplemented()
                return
            }
        }
        val args = call.arguments as? Map<*, *> ?: emptyMap<Any, Any>()
        val apiArg = args["api"] as? String ?: ""
        val kindLabel = when {
            Regex("""\.js(\?|;|#|$)""", RegexOption.IGNORE_CASE).containsMatchIn(apiArg) -> "JS 爬虫"
            Regex("""\.py(\?|;|#|$)""", RegexOption.IGNORE_CASE).containsMatchIn(apiArg) -> "PY 爬虫"
            else -> "JAR 爬虫"
        }
        val future: Future<String> = executor.submit<String> { runSpider(args) }
        // Wait off the main thread so a hung spider times out into a
        // readable error instead of spinning (or crashing) forever.
        Thread({
            try {
                val json = future.get(120, TimeUnit.SECONDS)
                if (json.length > 16 * 1024 * 1024) {
                    throw IllegalStateException("spider 返回数据过大（${json.length} 字符）")
                }
                postResult { result.success(json) }
            } catch (e: TimeoutException) {
                future.cancel(true)
                logCrash("spider 调用超时", e)
                postResult {
                    result.error("spider", "$kindLabel 运行失败：调用超时（120 秒无返回），请换一个站点重试", null)
                }
            } catch (e: Throwable) {
                val cause = generateSequence(e) { it.cause }.last()
                logCrash("spider 调用失败", cause)
                val raw = cause.message ?: cause.javaClass.simpleName
                val message = when {
                    raw.contains("Invalid URL") || raw.contains("no protocol") ||
                        raw.contains("unknown protocol") ->
                        "spider 拼出的地址无效（$raw），已尝试换路获取，仍失败请换一个站点"
                    raw.contains("Writable dex file") ->
                        "spider JAR 加载失败（文件权限问题），请重试"
                    cause is ClassNotFoundException || cause is NoClassDefFoundError ->
                        "spider 缺少运行类（${cause.message}），可能与本机不兼容，请换一个站点或配置"
                    cause is NoSuchMethodError || cause is NoSuchFieldError ->
                        "spider 调用了本机没有的方法（${cause.message}），可能与本机不兼容，请换一个站点或配置"
                    cause is UnsatisfiedLinkError ->
                        "spider 原生库加载失败（${cause.message}），请换一个站点"
                    else -> "${cause.javaClass.simpleName}：$raw"
                }
                postResult { result.error("spider", "$kindLabel 运行失败：$message", null) }
            }
        }, "tvbox-spider-wait").apply { isDaemon = true }.start()
    }

    private fun postResult(block: () -> Unit) {
        android.os.Handler(android.os.Looper.getMainLooper()).post {
            runCatching { block() }
        }
    }

    private fun logFile(): File? =
        context?.let { File(it.filesDir, "tvbox_spider.log") }

    private fun readLog(): String = runCatching {
        val file = logFile() ?: return ""
        if (!file.isFile) "" else file.readText().takeLast(32 * 1024)
    }.getOrDefault("")

    private fun logCrash(what: String, error: Throwable) {
        runCatching {
            val file = logFile() ?: return
            if (file.length() > 256 * 1024) file.delete()
            val trace = StringWriter().also { error.printStackTrace(PrintWriter(it)) }
            val time = SimpleDateFormat("yyyy-MM-dd HH:mm:ss", Locale.CHINA).format(Date())
            file.appendText("[$time] $what\n$trace\n")
        }
    }

    /**
     * A spider that spawns its own thread and throws there would
     * otherwise kill the whole app with no message. Log it and keep
     * the app alive; main-thread crashes still go to the system
     * handler (they cannot be recovered safely).
     */
    private fun installCrashGuard(ctx: Context) {
        if (guardInstalled) return
        guardInstalled = true
        val previous = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { thread, error ->
            val fromSpider = thread.name.contains("tvbox") ||
                error.stackTrace.any { it.className.startsWith("com.github.catvod.spider") || it.className.startsWith("com.chaquo.python") }
            runCatching {
                val file = File(ctx.filesDir, "tvbox_spider.log")
                if (file.length() > 256 * 1024) file.delete()
                val trace = StringWriter().also { error.printStackTrace(PrintWriter(it)) }
                val time = SimpleDateFormat("yyyy-MM-dd HH:mm:ss", Locale.CHINA).format(Date())
                file.appendText("[$time] 线程 ${thread.name} 未捕获异常\n$trace\n")
            }
            if (!fromSpider || thread == android.os.Looper.getMainLooper().thread) {
                previous?.uncaughtException(thread, error)
            }
        }
    }

    private fun runSpider(args: Map<*, *>): String {
        val ctx = context ?: throw IllegalStateException("no context")
        val api = args["api"] as? String ?: ""
        val jarRef = args["jar"] as? String ?: ""
        val ext = args["ext"] as? String ?: ""
        val siteKey = args["siteKey"] as? String ?: api
        val action = args["action"] as? String ?: ""
        val rawParams = args["args"] as? Map<*, *> ?: emptyMap<Any, Any>()
        val vipFlags = (rawParams["vipFlags"] as? List<*>)
            ?.mapNotNull { it?.toString()?.takeIf { flag -> flag.isNotBlank() } }
            ?: emptyList()
        val params = rawParams.entries
            .filter { it.key.toString() != "vipFlags" }
            .associate { it.key.toString() to it.value.toString() }
        if (Regex("""\.js(\?|;|#|$)""", RegexOption.IGNORE_CASE).containsMatchIn(api)) {
            val jsSpider = synchronized(jsSpiders) {
                jsSpiders.getOrPut("$siteKey|$api|$ext") {
                    TvBoxJsSpider(ctx, siteKey, api, ext) { what, error -> logCrash(what, error) }
                }
            }
            TvBoxLocalProxyServer.registerJs(siteKey, jsSpider)
            return jsSpider.call(action, params, vipFlags)
        }
        if (Regex("""\.py(\?|;|#|$)""", RegexOption.IGNORE_CASE).containsMatchIn(api)) {
            val pySpider = synchronized(pySpiders) {
                pySpiders.getOrPut("$siteKey|$api|$ext") {
                    TvBoxPySpider(ctx, siteKey, api, ext) { what, error -> logCrash(what, error) }
                }
            }
            TvBoxLocalProxyServer.registerPy(siteKey, pySpider)
            return pySpider.call(action, params, vipFlags)
        }
        val spider = synchronized(spiders) {
            spiders.getOrPut("$siteKey|$jarRef|$api") { loadSpider(ctx, api, jarRef, ext, siteKey) }
        }
        TvBoxLocalProxyServer.registerJarSpider(siteKey, spider)
        return when (action) {
            "home" -> spider.homeContent(true) ?: ""
            "homeVideo" -> spider.homeVideoContent() ?: ""
            "category" -> {
                val extend = HashMap<String, String>()
                params["ext"]?.let { raw ->
                    runCatching {
                        val obj = JSONObject(raw)
                        obj.keys().forEach { key -> extend[key] = obj.optString(key) }
                    }
                }
                spider.categoryContent(params["tid"] ?: "", params["pg"] ?: "1", true, extend) ?: ""
            }
            "detail" -> spider.detailContent(listOf(params["ids"] ?: "")) ?: ""
            "search" -> spider.searchContent(params["wd"] ?: "", false, params["pg"] ?: "1") ?: ""
            "play" -> spider.playerContent(params["flag"] ?: "", params["id"] ?: "", vipFlags) ?: ""
            else -> throw IllegalArgumentException("unknown spider action $action")
        }
    }

    private fun loadSpider(ctx: Context, api: String, jarRef: String, ext: String, siteKey: String): Spider {
        if (!api.startsWith("csp_")) throw IllegalArgumentException("不是 JAR 爬虫站点：$api")
        if (jarRef.isBlank()) throw IllegalArgumentException("配置里没有 spider JAR 地址")
        val jarFile = fetchJar(ctx, jarRef)
        // Android 14+ refuses to load a writable dex file; the JAR
        // must be read-only before DexClassLoader sees it.
        makeReadOnly(jarFile)
        // Optimized-dex dir: app-private code cache (writable dir is
        // fine; the runtime writes oat files there itself).
        val optimized = File(ctx.codeCacheDir, "tvbox_spider").apply { mkdirs() }
        val loader = DexClassLoader(
            jarFile.absolutePath, optimized.absolutePath,
            jarFile.parentFile?.absolutePath, ctx.classLoader,
        )
        // Remember the JAR's class loader and, when present, its static
        // com.github.catvod.spider.Proxy.proxy(Map) entry point so the
        // built-in local /proxy can route requests for this site.
        TvBoxLocalProxyServer.registerJar(siteKey, loader, findJarProxy(loader))
        // Many spider JARs expect their Init entry point called once
        // with the app context before any spider runs (FongMi/TV
        // JarLoader does the same); absent Init is fine.
        try {
            val init = loader.loadClass("com.github.catvod.spider.Init")
            init.getMethod("init", Context::class.java).invoke(null, ctx)
        } catch (e: Throwable) {
            // No Init class, no standard entry point, or Init itself
            // failed: log and continue; the spider call below reports
            // a readable error if it truly cannot run.
            logCrash("spider Init 失败（已跳过）", e)
        }
        val className = "com.github.catvod.spider." + api.removePrefix("csp_")
        val clazz = loader.loadClass(className)
        val spider = clazz.getDeclaredConstructor().newInstance() as Spider
        spider.siteKey = siteKey
        spider.net = Net(siteKey)
        spider.local = Local(siteKey)
        spider.init(ctx, ext)
        TvBoxLocalProxyServer.registerJarSpider(siteKey, spider)
        return spider
    }

    /** Reflects the JAR's static Proxy.proxy(Map) entry point, if it has one. */
    private fun findJarProxy(loader: DexClassLoader): Method? = try {
        val clazz = loader.loadClass("com.github.catvod.spider.Proxy")
        clazz.getMethod("proxy", Map::class.java)
    } catch (e: Throwable) {
        null
    }

    /**
     * Downloads (and caches) the spider JAR. Config refs are
     * `url;md5;<hash>`, `url;<hash>`, or a checksum URL
     * (`url;md5;<md5Url>` / `url;<md5Url>`). A checksum URL is fetched
     * as text and its 32-hex md5 extracted; a fetch failure does not
     * block (the cache is reused or the JAR downloaded again). A
     * checksum mismatch clears the cache and re-downloads once; if the
     * fresh bytes are a real JAR (zip magic) they are used anyway,
     * since the config is the user's own choice and hosts often update
     * the JAR without updating the hash in the config.
     */
    private fun fetchJar(ctx: Context, jarRef: String): File {
        val parts = jarRef.split(";").map { it.trim() }
        val url = parts[0]
        val md5Token = when {
            parts.size >= 3 && parts[1].equals("md5", ignoreCase = true) -> parts[2]
            parts.size >= 2 -> parts[1]
            else -> ""
        }
        val expectedMd5 = resolveJarMd5(md5Token)
        val dir = File(ctx.filesDir, "tvbox_jars").apply { mkdirs() }
        val name = md5(url) + ".jar"
        val file = File(dir, name)
        if (file.isFile && file.length() > 0) {
            val cached = file.readBytes()
            if (expectedMd5.isEmpty() || md5(cached) == expectedMd5) {
                // Cached by an older build: may still be writable.
                makeReadOnly(file)
                return file
            }
            deleteWritable(file)
        }
        var bytes = downloadJar(url)
        if (expectedMd5.isNotEmpty() && md5(bytes) != expectedMd5) {
            // Stale cache/CDN copy: fetch once more before judging.
            bytes = downloadJar(url)
        }
        if (bytes.isEmpty()) throw IllegalStateException("spider JAR 下载为空，请检查配置地址后重试")
        if (!isJar(bytes)) {
            throw IllegalStateException("spider JAR 下载到的不是 JAR 文件（可能是跳转页或地址失效），请换一个配置或稍后重试")
        }
        val tmp = File(dir, "$name.tmp")
        deleteWritable(tmp)
        tmp.writeBytes(bytes)
        deleteWritable(file)
        if (!tmp.renameTo(file)) {
            file.writeBytes(bytes)
            deleteWritable(tmp)
        }
        makeReadOnly(file)
        return file
    }

    /** Resolves a 32-hex md5 directly or fetches it from an md5 URL. */
    private fun resolveJarMd5(token: String): String {
        val value = token.trim()
        if (value.isEmpty()) return ""
        if (value.matches(Regex("[0-9a-fA-F]{32}"))) return value.lowercase()
        val lower = value.lowercase()
        if (!lower.startsWith("http://") && !lower.startsWith("https://")) return ""
        return runCatching {
            val client = TvBoxNetConfig.configure(OkHttpClient.Builder())
                .connectTimeout(10, TimeUnit.SECONDS)
                .readTimeout(10, TimeUnit.SECONDS)
                .build()
            val request = Request.Builder().url(value).header("User-Agent", "okhttp/3.15").build()
            client.newCall(request).execute().use { response ->
                if (!response.isSuccessful) return@use ""
                val text = response.body?.string() ?: ""
                Regex("[0-9a-fA-F]{32}").find(text)?.value?.lowercase() ?: ""
            }
        }.getOrDefault("")
    }

    /** Dex files must be read-only on Android 14+ to be loadable. */
    private fun makeReadOnly(file: File) {
        if (file.canWrite() && !file.setReadOnly()) {
            throw IllegalStateException("spider JAR 加载失败（文件权限问题），请重试")
        }
    }

    /** A read-only cached JAR must be made writable before replacing. */
    private fun deleteWritable(file: File) {
        if (file.exists()) {
            file.setWritable(true)
            file.delete()
        }
    }

    private fun isJar(bytes: ByteArray): Boolean =
        bytes.size > 4 && bytes[0] == 'P'.code.toByte() && bytes[1] == 'K'.code.toByte()

    /** GET the JAR through the shared TVBox client (trust-all, 30s, config headers). */
    private fun downloadJar(startUrl: String): ByteArray {
        val client = TvBoxNetConfig.configure(OkHttpClient.Builder()).build()
        val request = Request.Builder().url(startUrl).header("User-Agent", "okhttp/3.15").build()
        client.newCall(request).execute().use { response ->
            if (!response.isSuccessful) {
                throw IllegalStateException("spider JAR 下载失败（HTTP ${response.code}），请检查配置地址后重试")
            }
            return response.body?.bytes() ?: ByteArray(0)
        }
    }

    private fun md5(bytes: ByteArray): String =
        MessageDigest.getInstance("MD5").digest(bytes).joinToString("") { "%02x".format(it) }

    private fun md5(text: String): String = md5(text.toByteArray(Charsets.UTF_8))

    companion object {
        private const val CHANNEL = "swipe_flow/tvbox_spider"
        @Volatile private var guardInstalled = false
    }
}
