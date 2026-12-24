package com.tudoukey.swipeflow

import android.content.Context
import android.util.Base64
import com.dokar.quickjs.QuickJs
import com.dokar.quickjs.binding.function
import com.github.catvod.net.TvBoxNetConfig
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import okhttp3.MediaType.Companion.toMediaTypeOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONArray
import org.json.JSONObject
import org.jsoup.Jsoup
import org.jsoup.nodes.Document
import org.jsoup.nodes.Element
import java.io.File
import java.net.ConnectException
import java.net.SocketTimeoutException
import java.net.UnknownHostException
import java.security.MessageDigest
import java.util.concurrent.TimeUnit
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.IvParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * TVBox type-3 JS spider host: runs drpy/catvod scripts from the
 * user's own subscription config in QuickJS (dokar3/quickjs-kt,
 * Apache-2.0; QuickJS itself MIT), the same engine family FongMi/TV
 * uses for JS spiders. The approach is reimplemented here: a small
 * host shim provides the globals drpy scripts expect (`req`, `local`,
 * `console`, crypto helpers, `fetch`, `URL`, timers), then the
 * script's init/home/homeVod/category/detail/search/play entry
 * points are bridged to the same JSON shape JAR spiders return.
 *
 * Three script shapes are accepted: drpy2 engine scripts defining
 * global functions (ext is the rule URL/JSON), catvod scripts
 * exposing `__jsEvalReturn`, and ES-module scripts with a default
 * export object (imports are stripped; scripts that truly need
 * bundled libraries such as cheerio fail with a readable error).
 *
 * All calls run on the plugin's single spider thread with the same
 * timeout/crash-guard hardening as JAR spiders.
 */
class TvBoxJsSpider(
    private val context: Context,
    private val siteKey: String,
    private val api: String,
    private val ext: String,
    private val log: (String, Throwable) -> Unit,
) {
    private var quickJs: QuickJs? = null
    private var initialized = false

    @Synchronized
    fun call(action: String, params: Map<String, String>, vipFlags: List<String> = emptyList()): String {
        val js = quickJs ?: create().also { quickJs = it }
        if (!initialized) {
            initialized = true
            eval(js, "__initSpider(${JSONObject.quote(ext)})")
        }
        val args = JSONObject()
        params.forEach { (k, v) -> args.put(k, v) }
        if (vipFlags.isNotEmpty()) {
            val flags = JSONArray()
            vipFlags.forEach { flags.put(it) }
            args.put("vipFlags", flags)
        }
        val code = "__dispatch(${JSONObject.quote(action)}, ${JSONObject.quote(args.toString())})"
        return eval(js, code)
    }

    /** Calls the script's proxy(params) entry, used by the local /proxy server. */
    @Synchronized
    fun proxy(params: Map<String, String>): String {
        val js = quickJs ?: create().also { quickJs = it }
        if (!initialized) {
            initialized = true
            eval(js, "__initSpider(${JSONObject.quote(ext)})")
        }
        val args = JSONObject()
        params.forEach { (k, v) -> args.put(k, v) }
        return eval(js, "__dispatchProxy(${JSONObject.quote(args.toString())})")
    }

    @Synchronized
    fun destroy() {
        runCatching { quickJs?.close() }
        quickJs = null
        initialized = false
    }

    private fun eval(js: QuickJs, code: String): String = runBlocking {
        val result = js.evaluate<String>(code)
        result ?: ""
    }

    private fun create(): QuickJs {
        val script = fetchScript(api)
        val js = QuickJs.create(Dispatchers.Default)
        js.evaluationTimeoutMillis = 110_000
        js.memoryLimit = 256L * 1024 * 1024
        js.function("__hostCall") { args ->
            hostCall(args.getOrNull(0)?.toString() ?: "", args.getOrNull(1)?.toString() ?: "{}")
        }
        try {
            eval(js, SHIM)
            eval(js, COMPAT_SHIM)
            eval(js, transformModule(script))
            eval(js, SETUP)
        } catch (e: Throwable) {
            runCatching { js.close() }
            throw IllegalStateException("JS 脚本加载失败：${readable(e)}", e)
        }
        return js
    }

    private fun readable(e: Throwable): String {
        val cause = generateSequence(e) { it.cause }.last()
        val raw = (cause.message ?: cause.javaClass.simpleName).trim()
        val lower = raw.lowercase()
        val identifier = Regex("""([A-Za-z_$][\w$]*)\s+is not defined""")
            .find(raw)?.groupValues?.getOrNull(1)
        return when {
            raw.startsWith("缺少 JS 模块") -> raw.take(300)
            lower.contains("syntaxerror") || lower.contains("unexpected token") ||
                lower.contains("unexpected end") || lower.contains("invalid or unexpected token") ->
                "JS 脚本语法错误，可能与本机引擎不兼容（${raw.take(200)}），请换一个站点或配置"
            cause is SocketTimeoutException || lower.contains("timeout") || lower.contains("timed out") ->
                "网络请求超时，请检查网络或稍后重试（${raw.take(200)}）"
            cause is UnknownHostException || lower.contains("unable to resolve host") ||
                lower.contains("unknownhost") ->
                "网络域名解析失败，请检查网络连接（${raw.take(200)}）"
            cause is ConnectException || lower.contains("failed to connect") ||
                lower.contains("connection refused") ->
                "网络连接失败，请检查网络或换一个站点（${raw.take(200)}）"
            identifier != null ->
                "脚本用到了本机没有的运行库或模块（缺少「$identifier」），可能与本机不兼容，请换一个站点或配置"
            lower.contains("is not a function") ->
                "脚本调用了本机不支持的方法（${raw.take(200)}），可能缺少运行库或与本机不兼容，请换一个站点或配置"
            lower.contains("not a constructor") ->
                "脚本用到了本机不支持的运行库（${raw.take(200)}），可能与本机不兼容，请换一个站点或配置"
            else -> raw.take(300)
        }
    }

    /** Strips ESM syntax QuickJS global eval cannot take and binds bundled shims. */
    private fun transformModule(script: String): String {
        if (!script.contains("export") && !script.contains("import")) return script
        var out = script
        val strippedModules = mutableListOf<String>()
        // import { a, b as c } from 'cheerio' / 'crypto-js'
        out = Regex("""(?m)^[ \t]*import[ \t]*\{([^}]*)\}[ \t]*from[ \t]*['"]([^'"]+)['"];?[ \t]*$""")
            .replace(out) { m ->
                val spec = m.groupValues[2]
                val names = m.groupValues[1].replace(Regex("""\s+as\s+"""), ": ")
                when {
                    spec.contains("cheerio", ignoreCase = true) -> "const {$names} = globalThis.cheerio;"
                    spec.contains("crypto", ignoreCase = true) -> "const {$names} = globalThis.CryptoJS;"
                    else -> {
                        strippedModules.add(spec)
                        ""
                    }
                }
            }
        // import x from '...' / import * as x from '...'
        out = Regex("""(?m)^[ \t]*import[ \t]+[^\n]*?from[ \t]*['"]([^'"]+)['"];?[ \t]*$""")
            .replace(out) { m ->
                val spec = m.groupValues[1]
                when {
                    spec.contains("cheerio", ignoreCase = true) ||
                        spec.contains("crypto", ignoreCase = true) -> ""
                    else -> {
                        strippedModules.add(spec)
                        ""
                    }
                }
            }
        // import '...'
        out = Regex("""(?m)^[ \t]*import[ \t]*['"]([^'"]+)['"];?[ \t]*$""").replace(out) { m ->
            val spec = m.groupValues[1]
            when {
                spec.contains("cheerio", ignoreCase = true) ||
                    spec.contains("crypto", ignoreCase = true) -> ""
                else -> {
                    strippedModules.add(spec)
                    ""
                }
            }
        }
        out = out.replace(Regex("""export\s+default\s+"""), "globalThis.__spiderObj = ")
        out = Regex("""(?m)^[ \t]*export\s+(?=(const|let|var|function|class|async)\b)""")
            .replace(out, "")
        out = Regex("""(?m)^[ \t]*export\s*\{[^}]*\};?[ \t]*$""")
            .replace(out, "")
        if (strippedModules.isNotEmpty()) {
            val notes = strippedModules.distinct().joinToString("\n") { spec ->
                val safe = spec.replace("\\", "\\\\").replace("\"", "\\\"")
                "__noteModule(\"$safe\");"
            }
            out = notes + "\n" + out
        }
        return out
    }

    /**
     * Downloads (and caches) the spider script. A fresh copy is
     * preferred; the cache is the fallback when the host is down.
     */
    private fun fetchScript(url: String): String {
        if (!url.startsWith("http://") && !url.startsWith("https://")) {
            throw IllegalStateException("JS 脚本地址不是网络地址：$url")
        }
        val dir = File(context.filesDir, "tvbox_js").apply { mkdirs() }
        val file = File(dir, md5(url) + ".js")
        try {
            val bytes = download(url)
            if (bytes.isNotEmpty()) {
                runCatching { file.writeBytes(bytes) }
                return bytes.toString(Charsets.UTF_8)
            }
        } catch (e: Throwable) {
            if (!file.isFile || file.length() == 0L) {
                throw IllegalStateException("JS 脚本下载失败，请检查配置地址后重试（${readable(e)}）", e)
            }
            log("JS 脚本下载失败，使用缓存", e)
        }
        return try {
            file.readText()
        } catch (e: Throwable) {
            throw IllegalStateException("JS 脚本下载失败且本地缓存无法读取，请检查网络后重试（${readable(e)}）", e)
        }
    }

    private fun download(startUrl: String): ByteArray {
        val client = TvBoxNetConfig.configure(OkHttpClient.Builder()).build()
        val request = Request.Builder().url(startUrl).header("User-Agent", UA).build()
        client.newCall(request).execute().use { response ->
            if (!response.isSuccessful) {
                throw IllegalStateException("JS 脚本下载失败（HTTP ${response.code}）")
            }
            return response.body?.bytes() ?: ByteArray(0)
        }
    }

    // ------------------------------------------------------------ host

    private fun hostCall(name: String, json: String): String {
        val args = runCatching { JSONObject(json) }.getOrDefault(JSONObject())
        return try {
            when (name) {
                "req" -> hostReq(args)
                "localGet" -> JSONObject()
                    .put("value", prefs().getString(siteKey + "|" + args.optString("key"), null) ?: JSONObject.NULL)
                    .toString()
                "localSet" -> {
                    prefs().edit()
                        .putString(siteKey + "|" + args.optString("key"), args.optString("value"))
                        .apply()
                    "{}"
                }
                "localDelete" -> {
                    prefs().edit().remove(siteKey + "|" + args.optString("key")).apply()
                    "{}"
                }
                "log" -> {
                    log("JS 脚本日志：${args.optString("msg").take(500)}", RuntimeException("js log"))
                    "{}"
                }
                "sleep" -> {
                    Thread.sleep(args.optLong("ms", 0).coerceIn(0, 10_000))
                    "{}"
                }
                "md5" -> JSONObject().put("value", md5(args.optString("text"))).toString()
                "base64Encode" -> JSONObject().put(
                    "value",
                    Base64.encodeToString(args.optString("text").toByteArray(Charsets.UTF_8), Base64.NO_WRAP),
                ).toString()
                "base64Decode" -> JSONObject().put(
                    "value",
                    runCatching {
                        String(Base64.decode(args.optString("text"), Base64.DEFAULT), Charsets.UTF_8)
                    }.getOrDefault(""),
                ).toString()
                "aes" -> JSONObject().put("value", hostAes(args)).toString()
                "aesRaw" -> hostAesRaw(args)
                "hash" -> hostHash(args)
                "hmac" -> hostHmac(args)
                "base64" -> hostBase64(args)
                "html" -> hostHtml(args)
                "proxyUrl" -> {
                    val raw = args.optJSONObject("params")
                    val map = LinkedHashMap<String, String>()
                    if (raw != null) {
                        val keys = raw.keys()
                        while (keys.hasNext()) {
                            val key = keys.next()
                            map[key] = raw.optString(key)
                        }
                    }
                    JSONObject().put("value", proxyUrl(map, args.optBoolean("local", true))).toString()
                }
                else -> JSONObject().put("error", "unknown host call $name").toString()
            }
        } catch (e: Throwable) {
            JSONObject().put("error", readable(e)).toString()
        }
    }

    private fun prefs() = context.getSharedPreferences("tvbox_js_local", Context.MODE_PRIVATE)

    /** Real local /proxy URL for this JS site, routed with do=js&siteKey=... */
    private fun proxyUrl(params: Map<String, String>, local: Boolean): String {
        val base = com.github.catvod.Proxy.getUrl(local)
        val builder = android.net.Uri.parse(base).buildUpon()
        builder.appendQueryParameter("do", "js")
        builder.appendQueryParameter("siteKey", siteKey)
        for ((key, value) in params) {
            if (key == "do" || key == "siteKey") continue
            builder.appendQueryParameter(key, value)
        }
        return builder.build().toString()
    }

    private fun hostReq(args: JSONObject): String {
        val url = args.optString("url").trim()
        if (url.isEmpty()) throw IllegalArgumentException("请求地址为空")
        val opt = args.optJSONObject("opt") ?: JSONObject()
        val method = opt.optString("method", "GET").ifEmpty { "GET" }.uppercase()
        val rawTimeout = opt.optLong("timeout", 30_000)
        val timeoutMs = (if (rawTimeout in 1..99) rawTimeout * 1000 else rawTimeout).coerceIn(1_000, 60_000)
        val follow = when {
            !opt.has("redirect") || opt.isNull("redirect") -> true
            else -> when (val redirect = opt.opt("redirect")) {
                is Boolean -> redirect
                is Number -> redirect.toInt() != 0
                is String -> !(redirect.equals("false", true) || redirect == "0" || redirect.isEmpty())
                else -> true
            }
        }
        val client = TvBoxNetConfig.configure(OkHttpClient.Builder())
            .connectTimeout(timeoutMs, TimeUnit.MILLISECONDS)
            .readTimeout(timeoutMs, TimeUnit.MILLISECONDS)
            .writeTimeout(timeoutMs, TimeUnit.MILLISECONDS)
            .followRedirects(follow)
            .followSslRedirects(follow)
            .build()
        val builder = Request.Builder().url(url)
        var hasUa = false
        val headers = when (val rawHeaders = opt.opt("headers")) {
            is JSONObject -> rawHeaders
            is String -> runCatching { JSONObject(rawHeaders) }.getOrNull()
            else -> null
        }
        headers?.keys()?.forEach { key ->
            val value = headers.optString(key)
            if (value.isNotEmpty()) {
                runCatching { builder.header(key, value) }
                if (key.equals("User-Agent", ignoreCase = true)) hasUa = true
            }
        }
        if (!hasUa) {
            val host = runCatching { java.net.URI(url).host ?: "" }.getOrDefault("")
            val configUa = TvBoxNetConfig.headersFor(host).entries
                .firstOrNull { it.key.equals("User-Agent", ignoreCase = true) }?.value
            builder.header("User-Agent", configUa ?: UA)
        }
        val data = when {
            opt.has("data") && !opt.isNull("data") -> opt.opt("data")
            opt.has("body") && !opt.isNull("body") -> opt.opt("body")
            else -> null
        }
        if (method != "GET" && method != "HEAD") {
            val (bodyText, contentType) = when (data) {
                is JSONObject, is JSONArray -> data.toString() to "application/json; charset=utf-8"
                null -> "" to "application/x-www-form-urlencoded"
                else -> data.toString() to
                    (headers?.optString("Content-Type")?.takeIf { it.isNotEmpty() }
                        ?: "application/x-www-form-urlencoded")
            }
            builder.method(method, bodyText.toRequestBody(contentType.toMediaTypeOrNull()))
        } else {
            builder.method(method, null)
        }
        try {
            client.newCall(builder.build()).execute().use { response ->
                val bytes = response.body?.bytes() ?: ByteArray(0)
                val explicitCharset = opt.optString("charset").takeIf { it.isNotEmpty() }
                val headerCharset = response.body?.contentType()?.charset()?.name()
                val charsetName = explicitCharset ?: headerCharset ?: sniffHtmlCharset(bytes) ?: "UTF-8"
                val content = runCatching { String(bytes, charset(charsetName)) }
                    .getOrDefault(String(bytes, Charsets.UTF_8))
                val bufferOpt = opt.opt("buffer")
                val wantBase64 = opt.optBoolean("toBase64", false) ||
                    (bufferOpt is Number && bufferOpt.toInt() != 0) || bufferOpt == true
                val base64 = Base64.encodeToString(bytes, Base64.NO_WRAP)
                val headerObj = JSONObject()
                response.headers.names().forEach { name ->
                    val value = response.headers.values(name).joinToString("; ")
                    headerObj.put(name, value)
                    headerObj.put(name.lowercase(), value)
                }
                return JSONObject()
                    .put("content", if (wantBase64) base64 else content)
                    .put("text", content)
                    .put("base64", base64)
                    .put("headers", headerObj)
                    .put("code", response.code)
                    .put("statusCode", response.code)
                    .put("url", response.request.url.toString())
                    .toString()
            }
        } catch (e: Throwable) {
            throw IllegalStateException(readable(e), e)
        }
    }

    private fun sniffHtmlCharset(bytes: ByteArray): String? {
        val len = minOf(bytes.size, 4096)
        if (len <= 0) return null
        val head = String(bytes, 0, len, Charsets.ISO_8859_1)
        val match = Regex("(?i)charset\\s*=\\s*['\"]?([a-zA-Z0-9_\\-]+)").find(head) ?: return null
        return runCatching { charset(match.groupValues[1]).name() }.getOrNull()
    }

    /**
     * catvod `aesX(mode, encrypt, input, key, iv, outBase64)`:
     * mode like `AES/CBC/PKCS5Padding`; encrypted input is base64.
     */
    private fun hostAes(args: JSONObject): String {
        val mode = args.optString("mode", "AES/CBC/PKCS5Padding")
        val encrypt = args.optBoolean("encrypt", false)
        val input = args.optString("input")
        val key = args.optString("key")
        val iv = args.optString("iv")
        val outBase64 = args.optBoolean("outBase64", true)
        val algorithm = mode.substringBefore('/').uppercase()
            .let { if (it == "DESEDE" || it == "3DES") "DESede" else it }
        val cipher = Cipher.getInstance(mode)
        val keySpec = SecretKeySpec(key.toByteArray(Charsets.UTF_8), algorithm)
        val ivSpec = if (iv.isNotEmpty() && !mode.contains("/ECB/", ignoreCase = true)) {
            IvParameterSpec(iv.toByteArray(Charsets.UTF_8))
        } else {
            null
        }
        cipher.init(if (encrypt) Cipher.ENCRYPT_MODE else Cipher.DECRYPT_MODE, keySpec, ivSpec)
        val inputBytes = if (encrypt) {
            input.toByteArray(Charsets.UTF_8)
        } else {
            runCatching { Base64.decode(input, Base64.DEFAULT) }
                .getOrDefault(input.toByteArray(Charsets.UTF_8))
        }
        val out = cipher.doFinal(inputBytes)
        return if (encrypt && outBase64) {
            Base64.encodeToString(out, Base64.NO_WRAP)
        } else {
            String(out, Charsets.UTF_8)
        }
    }

    /** Raw-byte AES used by the CryptoJS compatibility layer. */
    private fun hostAesRaw(args: JSONObject): String {
        val mode = args.optString("mode", "CBC").uppercase()
        val padding = args.optString("padding", "Pkcs7")
        val encrypt = args.optBoolean("encrypt", false)
        val input = hexToBytes(args.optString("hex", ""))
        var key = hexToBytes(args.optString("keyHex", ""))
        var iv = hexToBytes(args.optString("ivHex", ""))
        if (key.isNotEmpty() && key.size < 16) key += ByteArray(16 - key.size)
        if (key.size != 16 && key.size != 24 && key.size != 32) {
            throw IllegalArgumentException("AES 密钥长度需为 16/24/32 字节（当前 ${key.size} 字节）")
        }
        val zeroPad = padding.equals("ZeroPadding", ignoreCase = true)
        val noPad = padding.equals("NoPadding", ignoreCase = true) || zeroPad
        val javaPadding = if (noPad) "NoPadding" else "PKCS5Padding"
        val transformation = if (mode == "ECB") "AES/ECB/$javaPadding" else "AES/$mode/$javaPadding"
        val cipher = Cipher.getInstance(transformation)
        val keySpec = SecretKeySpec(key, "AES")
        if (mode == "ECB") {
            cipher.init(if (encrypt) Cipher.ENCRYPT_MODE else Cipher.DECRYPT_MODE, keySpec)
        } else {
            if (iv.isEmpty()) throw IllegalArgumentException("AES-$mode 需要 iv")
            if (iv.size < 16) iv += ByteArray(16 - iv.size)
            cipher.init(if (encrypt) Cipher.ENCRYPT_MODE else Cipher.DECRYPT_MODE, keySpec, IvParameterSpec(iv))
        }
        var data = input
        if (encrypt && zeroPad) {
            val rem = data.size % 16
            if (rem != 0) data += ByteArray(16 - rem)
        }
        var out = cipher.doFinal(data)
        if (!encrypt && zeroPad) {
            var end = out.size
            while (end > 0 && out[end - 1] == 0.toByte()) end--
            out = out.copyOf(end)
        }
        val hex = bytesToHex(out)
        return JSONObject().put("hex", hex).put("value", hex).toString()
    }

    private fun hostHash(args: JSONObject): String {
        val algo = args.optString("algo", "md5").lowercase().replace("-", "")
        val name = when (algo) {
            "md5" -> "MD5"
            "sha1" -> "SHA-1"
            "sha256" -> "SHA-256"
            "sha384" -> "SHA-384"
            "sha512" -> "SHA-512"
            else -> throw IllegalArgumentException("不支持的哈希算法：$algo")
        }
        val bytes = MessageDigest.getInstance(name).digest(hexToBytes(args.optString("hex", "")))
        return JSONObject().put("hex", bytesToHex(bytes)).toString()
    }

    private fun hostHmac(args: JSONObject): String {
        val algo = args.optString("algo", "sha256").lowercase().replace("-", "")
        val name = when (algo) {
            "md5" -> "HmacMD5"
            "sha1" -> "HmacSHA1"
            "sha256" -> "HmacSHA256"
            "sha384" -> "HmacSHA384"
            "sha512" -> "HmacSHA512"
            else -> throw IllegalArgumentException("不支持的 HMAC 算法：$algo")
        }
        val mac = Mac.getInstance(name)
        val key = hexToBytes(args.optString("keyHex", ""))
        mac.init(SecretKeySpec(if (key.isEmpty()) ByteArray(1) else key, name))
        val out = mac.doFinal(hexToBytes(args.optString("hex", "")))
        return JSONObject().put("hex", bytesToHex(out)).toString()
    }

    private fun hostBase64(args: JSONObject): String {
        return when (args.optString("op", "encode")) {
            "decode" -> {
                val text = args.optString("text", "").trim()
                val cleaned = text.replace(Regex("\\s+"), "").replace('-', '+').replace('_', '/')
                val padded = when (cleaned.length % 4) {
                    2 -> "$cleaned=="
                    3 -> "$cleaned="
                    else -> cleaned
                }
                val bytes = runCatching { Base64.decode(padded, Base64.DEFAULT) }.getOrDefault(ByteArray(0))
                JSONObject().put("hex", bytesToHex(bytes)).toString()
            }
            else -> {
                val bytes = hexToBytes(args.optString("hex", ""))
                val value = Base64.encodeToString(bytes, Base64.NO_WRAP)
                JSONObject().put("value", value).put("text", value).toString()
            }
        }
    }

    private fun bytesToHex(bytes: ByteArray): String =
        bytes.joinToString("") { "%02x".format(it) }

    private fun hexToBytes(hex: String): ByteArray {
        val clean = hex.trim()
        if (clean.isEmpty()) return ByteArray(0)
        val size = clean.length / 2
        val out = ByteArray(size)
        var i = 0
        while (i < size) {
            val hi = Character.digit(clean[i * 2], 16)
            val lo = Character.digit(clean[i * 2 + 1], 16)
            if (hi < 0 || lo < 0) return out.copyOf(i)
            out[i] = ((hi shl 4) or lo).toByte()
            i++
        }
        return out
    }

    // ------------------------------------------------------------ html

    private class HtmlStep(val css: String, val eq: Int?, val excludes: List<String>)

    private class ParsedStep(
        val css: String,
        val filters: List<String>,
        val eq: Int?,
        val excludes: List<String>,
    )

    private val htmlDocs = object : LinkedHashMap<String, Document>(8, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, Document>?): Boolean = size > 4
    }

    private fun hostHtml(args: JSONObject): String {
        val op = args.optString("op", "select")
        val rawHtml = args.optString("html", "")
        if (op == "open") {
            val key = md5(rawHtml)
            synchronized(htmlDocs) {
                if (!htmlDocs.containsKey(key)) htmlDocs[key] = Jsoup.parse(rawHtml)
            }
            return JSONObject().put("key", key).toString()
        }
        if (op == "fragment") {
            val fragment = args.optString("fragment", "")
            val fkey = "frag:" + md5(fragment)
            val fdoc = Jsoup.parseBodyFragment(fragment)
            synchronized(htmlDocs) { htmlDocs[fkey] = fdoc }
            val items = JSONArray()
            addDescribed(items, fdoc.body().children(), fkey, emptyList())
            return JSONObject().put("key", fkey).put("items", items).toString()
        }
        var key = args.optString("key", "")
        if (key.isEmpty() && rawHtml.isNotEmpty()) {
            key = md5(rawHtml)
            synchronized(htmlDocs) {
                if (!htmlDocs.containsKey(key)) htmlDocs[key] = Jsoup.parse(rawHtml)
            }
        }
        val doc = synchronized(htmlDocs) { htmlDocs[key] }
            ?: return JSONObject().put("error", "HTML 解析缓存已失效，请重新加载").toString()
        val out = JSONObject().put("key", key)
        try {
            when (op) {
                "documentHtml" -> out.put("value", doc.html())
                "root" -> {
                    val items = JSONArray()
                    addDescribed(items, doc.children(), key, emptyList())
                    out.put("items", items)
                }
                "select" -> {
                    val paths = args.optJSONArray("paths")
                    val base: List<Element>? = if (paths == null || paths.length() == 0) {
                        null
                    } else {
                        val list = ArrayList<Element>()
                        for (i in 0 until paths.length()) {
                            resolvePath(doc, paths.optJSONArray(i))?.let { list.add(it) }
                        }
                        list
                    }
                    val steps = ArrayList<HtmlStep>()
                    val rawSteps = args.optJSONArray("steps")
                    if (rawSteps != null && rawSteps.length() > 0) {
                        for (i in 0 until rawSteps.length()) {
                            val obj = rawSteps.optJSONObject(i) ?: continue
                            val excludes = ArrayList<String>()
                            val ex = obj.optJSONArray("excludes")
                            if (ex != null) {
                                for (j in 0 until ex.length()) {
                                    val item = ex.optString(j, "").trim()
                                    if (item.isNotEmpty()) excludes.add(item)
                                }
                            }
                            steps.add(
                                HtmlStep(
                                    obj.optString("sel", "").trim(),
                                    if (obj.has("eq") && !obj.isNull("eq")) obj.optInt("eq") else null,
                                    excludes,
                                ),
                            )
                        }
                    } else {
                        steps.add(HtmlStep(args.optString("selector", "").trim(), null, emptyList()))
                    }
                    val matched = runSelect(doc, base, steps)
                    val excludes = ArrayList<String>()
                    for (step in steps) excludes.addAll(step.excludes)
                    val items = JSONArray()
                    addDescribed(items, matched, key, excludes)
                    out.put("items", items)
                }
                "children" -> {
                    val selector = args.optString("selector", "").trim()
                    val paths = args.optJSONArray("paths") ?: JSONArray()
                    val items = JSONArray()
                    for (i in 0 until paths.length()) {
                        val base = resolvePath(doc, paths.optJSONArray(i)) ?: continue
                        val kids = if (selector.isNotEmpty()) {
                            base.children().filter { runCatching { it.`is`(selector) }.getOrDefault(false) }
                        } else {
                            base.children()
                        }
                        addDescribed(items, kids, key, emptyList())
                        if (items.length() >= 800) break
                    }
                    out.put("items", items)
                }
                "parent" -> {
                    val selector = args.optString("selector", "").trim()
                    val paths = args.optJSONArray("paths") ?: JSONArray()
                    val items = JSONArray()
                    val seen = HashSet<String>()
                    for (i in 0 until paths.length()) {
                        val base = resolvePath(doc, paths.optJSONArray(i)) ?: continue
                        val parent = base.parent() ?: continue
                        if (parent is Document) continue
                        if (selector.isNotEmpty() &&
                            !runCatching { parent.`is`(selector) }.getOrDefault(false)
                        ) continue
                        if (!seen.add(pathArray(parent).toString())) continue
                        items.put(describe(parent, key))
                    }
                    out.put("items", items)
                }
                "is" -> {
                    val selector = args.optString("selector", "").trim()
                    val paths = args.optJSONArray("paths") ?: JSONArray()
                    var matchedAny = false
                    if (selector.isNotEmpty()) {
                        for (i in 0 until paths.length()) {
                            val el = resolvePath(doc, paths.optJSONArray(i)) ?: continue
                            if (runCatching { el.`is`(selector) }.getOrDefault(false)) {
                                matchedAny = true
                                break
                            }
                        }
                    }
                    out.put("matched", matchedAny)
                }
                else -> out.put("error", "unknown html op $op")
            }
        } catch (e: Throwable) {
            out.put("error", readable(e))
        }
        return out.toString()
    }

    private fun runSelect(doc: Document, base: List<Element>?, rawSteps: List<HtmlStep>): List<Element> {
        if (rawSteps.isEmpty()) return emptyList()
        val steps = rawSteps.map { step ->
            val parsed = parseCssPositional(step.css)
            ParsedStep(parsed.first, parsed.second, step.eq, step.excludes)
        }
        var current: List<Element>? = base
        for (step in steps) {
            val matched = LinkedHashSet<Element>()
            val css = step.css.trim()
            if (css.isNotEmpty()) {
                val contexts: List<Element> = current ?: listOf(doc)
                for (ctx in contexts) {
                    val found = runCatching { ctx.select(css) }.getOrNull() ?: continue
                    matched.addAll(found)
                }
            }
            var list = matched.toList()
            for (filter in step.filters) list = applyPositionFilter(list, filter)
            if (step.eq != null) list = applyEq(list, step.eq)
            current = list
            if (current.isEmpty()) break
        }
        return current ?: emptyList()
    }

    private fun parseCssPositional(raw: String): Pair<String, List<String>> {
        val combined = Regex(""":(eq|lt|gt)\(\s*(-?\d+)\s*\)|:(first|last|even|odd)(?![\w-])""")
        val filters = ArrayList<String>()
        val matches = combined.findAll(raw).toList()
        if (matches.isEmpty()) return raw to filters
        val clean = combined.replace(raw, "").trim()
        for (m in matches) {
            when (m.groupValues[1]) {
                "eq" -> filters.add("eq:${m.groupValues[2]}")
                "lt" -> filters.add("lt:${m.groupValues[2]}")
                "gt" -> filters.add("gt:${m.groupValues[2]}")
                else -> {
                    val kind = m.groupValues[3]
                    filters.add(
                        when (kind) {
                            "first" -> "eq:0"
                            "last" -> "eq:-1"
                            else -> "$kind:0"
                        },
                    )
                }
            }
        }
        return clean to filters
    }

    private fun applyPositionFilter(list: List<Element>, filter: String): List<Element> {
        val parts = filter.split(":")
        val kind = parts.getOrNull(0) ?: return list
        val n = parts.getOrNull(1)?.toIntOrNull() ?: return list
        return when (kind) {
            "eq" -> applyEq(list, n)
            "lt" -> if (n <= 0) emptyList() else list.take(n)
            "gt" -> if (n < 0) list else list.drop(n + 1)
            "even" -> list.filterIndexed { index, _ -> index % 2 == 0 }
            "odd" -> list.filterIndexed { index, _ -> index % 2 == 1 }
            else -> list
        }
    }

    private fun applyEq(list: List<Element>, n: Int): List<Element> {
        val index = if (n < 0) list.size + n else n
        return if (index in list.indices) listOf(list[index]) else emptyList()
    }

    private fun addDescribed(
        items: JSONArray,
        elements: Collection<Element>,
        key: String,
        excludes: List<String>,
    ) {
        for (el in elements) {
            if (items.length() >= 800) break
            var source = el
            if (excludes.isNotEmpty()) {
                val clone = el.clone()
                for (ex in excludes) {
                    runCatching { clone.select(ex).remove() }
                }
                source = clone
            }
            items.put(describe(source, key, el))
        }
    }

    private fun describe(el: Element, key: String, pathSource: Element = el): JSONObject {
        val attrs = JSONObject()
        for (attr in el.attributes()) attrs.put(attr.key, attr.value)
        return JSONObject()
            .put("k", key)
            .put("p", pathArray(pathSource))
            .put("tag", el.tagName())
            .put("text", el.text())
            .put("html", el.html())
            .put("outer", el.outerHtml())
            .put("attrs", attrs)
    }

    private fun pathArray(el: Element): JSONArray {
        val stack = ArrayList<Int>()
        var current: Element? = el
        while (current != null && current !is Document) {
            val parent = current.parent() ?: break
            stack.add(current.elementSiblingIndex())
            current = parent
        }
        stack.reverse()
        val arr = JSONArray()
        for (index in stack) arr.put(index)
        return arr
    }

    private fun resolvePath(doc: Document, path: JSONArray?): Element? {
        if (path == null) return doc
        var current: Element = doc
        for (i in 0 until path.length()) {
            val index = path.optInt(i, -1)
            if (index < 0) return null
            val next = runCatching { current.child(index) }.getOrNull() ?: return null
            current = next
        }
        return current
    }

    private fun md5(text: String): String =
        MessageDigest.getInstance("MD5").digest(text.toByteArray(Charsets.UTF_8))
            .joinToString("") { "%02x".format(it) }

    companion object {
        private const val UA =
            "Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36"

        /** Host globals drpy/catvod scripts expect, over __hostCall. */
        private val SHIM = """
            globalThis.__host = function (name, args) {
              var raw = __hostCall(name, JSON.stringify(args || {}));
              var out = JSON.parse(raw || '{}');
              if (out && out.error) throw new Error(out.error);
              return out;
            };
            globalThis.console = {
              log: function () { __host('log', {msg: Array.prototype.join.call(arguments, ' ')}); },
              info: function () { __host('log', {msg: Array.prototype.join.call(arguments, ' ')}); },
              warn: function () { __host('log', {msg: Array.prototype.join.call(arguments, ' ')}); },
              error: function () { __host('log', {msg: Array.prototype.join.call(arguments, ' ')}); },
              debug: function () {}
            };
            globalThis.print = globalThis.console.log;
            globalThis.proxyUrl = function (params, local) {
              params = params || {};
              var clean = {};
              Object.keys(params).forEach(function (k) {
                if (k === 'do' || k === 'siteKey') throw new TypeError('Proxy parameters cannot override routing');
                clean[k] = String(params[k]);
              });
              return __host('proxyUrl', {params: clean, local: local !== false}).value;
            };
            globalThis.getProxyUrl = function (params) { return globalThis.proxyUrl(params || {}, true); };
            globalThis.local = {
              get: function (key, def) {
                var v = __host('localGet', {key: String(key)}).value;
                return (v === null || v === undefined) ? (def === undefined ? '' : def) : v;
              },
              set: function (key, value) { __host('localSet', {key: String(key), value: String(value)}); },
              delete: function (key) { __host('localDelete', {key: String(key)}); },
              getItem: function (key) { var v = this.get(key, null); return v; },
              setItem: function (key, value) { this.set(key, value); },
              removeItem: function (key) { this.delete(key); }
            };
            globalThis.localStorage = globalThis.local;
            globalThis.req = function (url, opt) {
              opt = opt || {};
              var res = __host('req', {url: String(url), opt: opt});
              if (opt.withHeaders || opt.withStatusCode) return res;
              return res.content;
            };
            globalThis.fetch = async function (url, opt) {
              opt = opt || {};
              var res = __host('req', {url: String(url), opt: opt});
              return {
                status: res.code,
                ok: res.code >= 200 && res.code < 300,
                url: res.url,
                headers: { get: function (n) { return res.headers[String(n).toLowerCase()] || null; } },
                text: async function () { return res.content; },
                json: async function () { return JSON.parse(res.content); }
              };
            };
            globalThis.setTimeout = function (fn, ms) {
              var args = Array.prototype.slice.call(arguments, 2);
              __host('sleep', {ms: Math.min(Number(ms) || 0, 3000)});
              if (typeof fn === 'function') fn.apply(null, args);
              return 0;
            };
            globalThis.clearTimeout = function () {};
            globalThis.setInterval = function () { return 0; };
            globalThis.clearInterval = function () {};
            globalThis.md5X = function (text) { return __host('md5', {text: String(text)}).value; };
            globalThis.base64Encode = function (text) { return __host('base64Encode', {text: String(text)}).value; };
            globalThis.base64Decode = function (text) { return __host('base64Decode', {text: String(text)}).value; };
            globalThis.btoa = globalThis.base64Encode;
            globalThis.atob = globalThis.base64Decode;
            globalThis.aesX = function (mode, encrypt, input, key, iv, outBase64) {
              return __host('aes', {mode: String(mode), encrypt: !!encrypt, input: String(input),
                key: String(key), iv: iv ? String(iv) : '', outBase64: outBase64 !== false}).value;
            };
            if (typeof globalThis.URL === 'undefined') {
              globalThis.URL = function (url, base) {
                var full = String(url);
                if (base && !/^[a-z][a-z0-9+.-]*:/i.test(full)) {
                  var b = String(base);
                  if (full.indexOf('//') === 0) full = b.split(':')[0] + ':' + full;
                  else if (full.charAt(0) === '/') full = b.replace(/^([a-z][a-z0-9+.-]*:\/\/[^\/]+).*/i, '$1') + full;
                  else full = b.replace(/[^\/]*$/, '') + full;
                }
                var m = full.match(/^([a-z][a-z0-9+.-]*:)\/\/([^\/:?#]+)(?::(\d+))?([^?#]*)(\?[^#]*)?(#.*)?$/i);
                if (!m) throw new Error('Invalid URL: ' + full);
                this.href = full;
                this.protocol = m[1];
                this.hostname = m[2];
                this.port = m[3] || '';
                this.host = this.hostname + (this.port ? ':' + this.port : '');
                this.pathname = m[4] || '/';
                this.search = m[5] || '';
                this.hash = m[6] || '';
                this.origin = this.protocol + '//' + this.host;
                var params = {};
                this.search.replace(/^\?/, '').split('&').forEach(function (pair) {
                  if (!pair) return;
                  var i = pair.indexOf('=');
                  params[decodeURIComponent(i < 0 ? pair : pair.slice(0, i))] =
                    i < 0 ? '' : decodeURIComponent(pair.slice(i + 1).replace(/\+/g, ' '));
                });
                this.searchParams = {
                  get: function (k) { return k in params ? params[k] : null; },
                  has: function (k) { return k in params; },
                  set: function (k, v) { params[k] = String(v); },
                  toString: function () {
                    return Object.keys(params).map(function (k) {
                      return encodeURIComponent(k) + '=' + encodeURIComponent(params[k]);
                    }).join('&');
                  }
                };
              };
              globalThis.URL.prototype.toString = function () { return this.href; };
            }
            if (typeof globalThis.URLSearchParams === 'undefined') {
              globalThis.URLSearchParams = function (init) {
                this._p = {};
                var self = this;
                if (typeof init === 'string') {
                  init.replace(/^\?/, '').split('&').forEach(function (pair) {
                    if (!pair) return;
                    var i = pair.indexOf('=');
                    self._p[decodeURIComponent(i < 0 ? pair : pair.slice(0, i))] =
                      i < 0 ? '' : decodeURIComponent(pair.slice(i + 1).replace(/\+/g, ' '));
                  });
                } else if (init && typeof init === 'object') {
                  Object.keys(init).forEach(function (k) { self._p[k] = String(init[k]); });
                }
              };
              globalThis.URLSearchParams.prototype.get = function (k) { return k in this._p ? this._p[k] : null; };
              globalThis.URLSearchParams.prototype.has = function (k) { return k in this._p; };
              globalThis.URLSearchParams.prototype.set = function (k, v) { this._p[k] = String(v); };
              globalThis.URLSearchParams.prototype.append = function (k, v) { this._p[k] = String(v); };
              globalThis.URLSearchParams.prototype.toString = function () {
                var p = this._p;
                return Object.keys(p).map(function (k) {
                  return encodeURIComponent(k) + '=' + encodeURIComponent(p[k]);
                }).join('&');
              };
            }
        """.trimIndent()

        /**
         * Compatibility shims for drpy2/catvod scripts: cheerio (jsoup-backed
         * DOM queries), CryptoJS (Java crypto), Hiker pdfh/pdfa/pd and
         * require() for the bundled modules.
         */
        private val COMPAT_SHIM = """
globalThis.__notes = globalThis.__notes || [];
globalThis.__noteModule = function (name) { globalThis.__notes.push(String(name)); };

function __bytesToHex(bytes) {
  var out = '';
  for (var i = 0; i < bytes.length; i++) {
    var h = ((bytes[i] & 0xff) + 0x100).toString(16).slice(1);
    out += h;
  }
  return out;
}
function __hexToBytes(hex) {
  var s = String(hex == null ? '' : hex).replace(/[^0-9a-fA-F]/g, '');
  if (s.length % 2 === 1) s = s.slice(0, s.length - 1);
  var out = [];
  for (var i = 0; i < s.length; i += 2) out.push(parseInt(s.slice(i, i + 2), 16));
  return out;
}
function __utf8Encode(str) {
  var s = String(str == null ? '' : str);
  var out = [];
  for (var i = 0; i < s.length; i++) {
    var c = s.charCodeAt(i);
    if (c < 0x80) {
      out.push(c);
    } else if (c < 0x800) {
      out.push(0xc0 | (c >> 6), 0x80 | (c & 0x3f));
    } else if (c >= 0xd800 && c <= 0xdbff && i + 1 < s.length) {
      var c2 = s.charCodeAt(++i);
      var cp = 0x10000 + ((c - 0xd800) << 10) + (c2 - 0xdc00);
      out.push(0xf0 | (cp >> 18), 0x80 | ((cp >> 12) & 0x3f), 0x80 | ((cp >> 6) & 0x3f), 0x80 | (cp & 0x3f));
    } else {
      out.push(0xe0 | (c >> 12), 0x80 | ((c >> 6) & 0x3f), 0x80 | (c & 0x3f));
    }
  }
  return out;
}
function __utf8Decode(bytes) {
  var out = '';
  var i = 0;
  while (i < bytes.length) {
    var b = bytes[i++] & 0xff;
    if (b < 0x80) {
      out += String.fromCharCode(b);
    } else if (b >= 0xc0 && b < 0xe0 && i < bytes.length) {
      out += String.fromCharCode(((b & 0x1f) << 6) | (bytes[i++] & 0x3f));
    } else if (b >= 0xe0 && b < 0xf0 && i + 1 < bytes.length) {
      out += String.fromCharCode(((b & 0x0f) << 12) | ((bytes[i++] & 0x3f) << 6) | (bytes[i++] & 0x3f));
    } else if (b >= 0xf0 && i + 2 < bytes.length) {
      var cp = ((b & 0x07) << 18) | ((bytes[i++] & 0x3f) << 12) | ((bytes[i++] & 0x3f) << 6) | (bytes[i++] & 0x3f);
      cp -= 0x10000;
      out += String.fromCharCode(0xd800 + (cp >> 10), 0xdc00 + (cp & 0x3ff));
    }
  }
  return out;
}
function __latin1Encode(bytes) {
  var out = '';
  for (var i = 0; i < bytes.length; i++) out += String.fromCharCode(bytes[i] & 0xff);
  return out;
}
function __padBytesTo(bytes, n) {
  var out = bytes.slice();
  while (out.length < n) out.push(0);
  return out;
}

// ---------------------------------------------------------------- CryptoJS

function __wa(bytes) {
  var arr = [];
  for (var i = 0; i < bytes.length; i++) arr.push(bytes[i] & 0xff);
  return {
    _isWordArray: true,
    bytes: arr,
    sigBytes: arr.length,
    words: arr,
    toString: function (enc) {
      if (enc && typeof enc.stringify === 'function') return enc.stringify(this);
      return __bytesToHex(arr);
    },
    concat: function (other) {
      return __wa(arr.concat(__waBytes(other)));
    },
    clone: function () { return __wa(arr); }
  };
}
function __waBytes(v) {
  if (v === null || v === undefined) return [];
  if (typeof v === 'string') return __utf8Encode(v);
  if (v._isWordArray && v.bytes) return v.bytes.slice();
  if (Array.isArray(v)) {
    var out = [];
    for (var i = 0; i < v.length; i++) out.push(v[i] & 0xff);
    return out;
  }
  if (typeof v.length === 'number') {
    var arr = [];
    for (var j = 0; j < v.length; j++) arr.push(v[j] & 0xff);
    return arr;
  }
  return [];
}

var __encUtf8 = {
  _name: 'Utf8',
  parse: function (str) { return __wa(__utf8Encode(str)); },
  stringify: function (wa) { return __utf8Decode(__waBytes(wa)); }
};
var __encBase64 = {
  _name: 'Base64',
  parse: function (str) {
    var r = __host('base64', {op: 'decode', text: String(str == null ? '' : str)});
    return __wa(__hexToBytes(r.hex || ''));
  },
  stringify: function (wa) {
    var r = __host('base64', {op: 'encode', hex: __bytesToHex(__waBytes(wa))});
    return r.value || '';
  }
};
var __encHex = {
  _name: 'Hex',
  parse: function (str) { return __wa(__hexToBytes(str)); },
  stringify: function (wa) { return __bytesToHex(__waBytes(wa)); }
};
var __encLatin1 = {
  _name: 'Latin1',
  parse: function (str) {
    var s = String(str == null ? '' : str);
    var out = [];
    for (var i = 0; i < s.length; i++) out.push(s.charCodeAt(i) & 0xff);
    return __wa(out);
  },
  stringify: function (wa) { return __latin1Encode(__waBytes(wa)); }
};

function __hashBytes(algo, msg) {
  var r = __host('hash', {algo: algo, hex: __bytesToHex(__waBytes(msg))});
  return __hexToBytes(r.hex || '');
}
function __hash(algo, msg) {
  return __wa(__hashBytes(algo, msg));
}
function __hmac(algo, msg, key) {
  var r = __host('hmac', {
    algo: algo,
    hex: __bytesToHex(__waBytes(msg)),
    keyHex: __bytesToHex(__waBytes(key))
  });
  return __wa(__hexToBytes(r.hex || ''));
}

var __modeCBC = {_name: 'CBC'};
var __modeECB = {_name: 'ECB'};
var __modeCFB = {_name: 'CFB'};
var __modeOFB = {_name: 'OFB'};
var __modeCTR = {_name: 'CTR'};
var __padPkcs7 = {_name: 'Pkcs7'};
var __padNo = {_name: 'NoPadding'};
var __padZero = {_name: 'ZeroPadding'};

function __aesCfg(cfg) {
  cfg = cfg || {};
  return {
    mode: cfg.mode && cfg.mode._name ? cfg.mode._name : 'CBC',
    padding: cfg.padding && cfg.padding._name ? cfg.padding._name : 'Pkcs7',
    iv: cfg.iv !== undefined && cfg.iv !== null ? __waBytes(cfg.iv) : [],
    format: cfg.format && cfg.format._name ? cfg.format._name : ''
  };
}
function __evpBytesToKey(passBytes, saltBytes, keyLen, ivLen) {
  var derived = [];
  var prev = [];
  while (derived.length < keyLen + ivLen) {
    var input = prev.concat(passBytes).concat(saltBytes);
    prev = __hashBytes('md5', __wa(input));
    derived = derived.concat(prev);
  }
  return {
    key: derived.slice(0, keyLen),
    iv: derived.slice(keyLen, keyLen + ivLen)
  };
}
function __aesEncrypt(message, key, cfg) {
  var c = __aesCfg(cfg);
  var plain = __waBytes(message);
  var passphrase = typeof key === 'string' ? key : null;
  var keyBytes, ivBytes, prefix = [];
  if (passphrase !== null) {
    var salt = [];
    for (var i = 0; i < 8; i++) salt.push(Math.floor(Math.random() * 256));
    var kd = __evpBytesToKey(__utf8Encode(passphrase), salt, 32, 16);
    keyBytes = kd.key;
    ivBytes = kd.iv;
    prefix = __utf8Encode('Salted__').concat(salt);
  } else {
    keyBytes = __waBytes(key);
    if (keyBytes.length > 0 && keyBytes.length < 16) keyBytes = __padBytesTo(keyBytes, 16);
    ivBytes = c.iv.slice();
    if (ivBytes.length > 0 && ivBytes.length < 16) ivBytes = __padBytesTo(ivBytes, 16);
  }
  var r = __host('aesRaw', {
    mode: c.mode,
    padding: c.padding,
    encrypt: true,
    hex: __bytesToHex(plain),
    keyHex: __bytesToHex(keyBytes),
    ivHex: __bytesToHex(ivBytes)
  });
  var out = __hexToBytes(r.hex || '');
  var all = prefix.concat(out);
  return {
    _isCipherParams: true,
    ciphertext: __wa(out),
    key: __wa(keyBytes),
    iv: __wa(ivBytes),
    _raw: all,
    toString: function (enc) {
      var name = enc && enc._name ? enc._name : '';
      if (name === 'Hex') return __bytesToHex(out);
      if (name === 'Latin1') return __latin1Encode(out);
      if (name === 'Utf8') return __utf8Decode(out);
      var b64 = __host('base64', {op: 'encode', hex: __bytesToHex(all)});
      return b64.value || '';
    }
  };
}
function __aesDecrypt(ciphertext, key, cfg) {
  var c = __aesCfg(cfg);
  var raw;
  try {
    if (ciphertext && ciphertext._isCipherParams) {
      raw = ciphertext._raw.slice();
    } else if (ciphertext && ciphertext._isWordArray) {
      raw = ciphertext.bytes.slice();
    } else {
      var s = String(ciphertext == null ? '' : ciphertext).trim();
      if (c.format === 'Hex') {
        raw = __hexToBytes(s);
      } else {
        var decoded = __host('base64', {op: 'decode', text: s});
        raw = __hexToBytes(decoded.hex || '');
      }
    }
    var passphrase = typeof key === 'string' ? key : null;
    var salt = null;
    if (raw.length >= 16 && __utf8Decode(raw.slice(0, 8)) === 'Salted__') {
      salt = raw.slice(8, 16);
      raw = raw.slice(16);
    }
    var keyBytes, ivBytes;
    if (passphrase !== null) {
      var kd = __evpBytesToKey(__utf8Encode(passphrase), salt || [], 32, 16);
      keyBytes = kd.key;
      ivBytes = kd.iv;
    } else {
      keyBytes = __waBytes(key);
      if (keyBytes.length > 0 && keyBytes.length < 16) keyBytes = __padBytesTo(keyBytes, 16);
      ivBytes = c.iv.slice();
      if (ivBytes.length > 0 && ivBytes.length < 16) ivBytes = __padBytesTo(ivBytes, 16);
    }
    var r = __host('aesRaw', {
      mode: c.mode,
      padding: c.padding,
      encrypt: false,
      hex: __bytesToHex(raw),
      keyHex: __bytesToHex(keyBytes),
      ivHex: __bytesToHex(ivBytes)
    });
    return __wa(__hexToBytes(r.hex || ''));
  } catch (e) {
    return __wa([]);
  }
}

var CryptoJS = {
  enc: {Utf8: __encUtf8, Base64: __encBase64, Hex: __encHex, Latin1: __encLatin1},
  lib: {
    WordArray: {
      create: function (init, sigBytes) {
        var bytes = __waBytes(init);
        if (typeof sigBytes === 'number' && sigBytes >= 0 && sigBytes < bytes.length) {
          bytes = bytes.slice(0, sigBytes);
        }
        return __wa(bytes);
      },
      random: function (nBytes) {
        var b = [];
        for (var i = 0; i < nBytes; i++) b.push(Math.floor(Math.random() * 256));
        return __wa(b);
      }
    },
    CipherParams: {
      create: function (obj) {
        obj = obj || {};
        var wa = obj.ciphertext && obj.ciphertext._isWordArray
          ? obj.ciphertext
          : __wa(__waBytes(obj.ciphertext));
        var raw = wa.bytes.slice();
        return {
          _isCipherParams: true,
          ciphertext: wa,
          _raw: raw,
          toString: function (enc) {
            var name = enc && enc._name ? enc._name : '';
            if (name === 'Hex') return __bytesToHex(raw);
            var b64 = __host('base64', {op: 'encode', hex: __bytesToHex(raw)});
            return b64.value || '';
          }
        };
      }
    }
  },
  MD5: function (msg) { return __hash('md5', msg); },
  SHA1: function (msg) { return __hash('sha1', msg); },
  SHA256: function (msg) { return __hash('sha256', msg); },
  SHA512: function (msg) { return __hash('sha512', msg); },
  HmacMD5: function (msg, key) { return __hmac('md5', msg, key); },
  HmacSHA1: function (msg, key) { return __hmac('sha1', msg, key); },
  HmacSHA256: function (msg, key) { return __hmac('sha256', msg, key); },
  HmacSHA512: function (msg, key) { return __hmac('sha512', msg, key); },
  AES: {
    encrypt: function (message, key, cfg) { return __aesEncrypt(message, key, cfg); },
    decrypt: function (ciphertext, key, cfg) { return __aesDecrypt(ciphertext, key, cfg); }
  },
  mode: {CBC: __modeCBC, ECB: __modeECB, CFB: __modeCFB, OFB: __modeOFB, CTR: __modeCTR},
  pad: {
    Pkcs7: __padPkcs7,
    NoPadding: __padNo,
    ZeroPadding: __padZero,
    AnsiX923: __padPkcs7,
    Iso10126: __padPkcs7
  },
  format: {
    OpenSSL: {_name: 'OpenSSL'},
    Hex: {_name: 'Hex'}
  },
  toString: function () { return '[CryptoJS compatible]'; }
};
globalThis.CryptoJS = globalThis.CryptoJS || CryptoJS;
globalThis.getCryptoJS = globalThis.getCryptoJS || function () { return ''; };

// ---------------------------------------------------------------- cheerio

function __htmlCall(args) {
  return __host('html', args || {});
}
function __cheerioItem(raw) {
  if (!raw || typeof raw !== 'object') return raw;
  if (!raw.attribs) raw.attribs = raw.attrs || {};
  if (!raw.name) raw.name = raw.tag || '';
  if (!raw.tagName) raw.tagName = raw.tag || '';
  if (!raw.type) raw.type = 'tag';
  return raw;
}
function __makeCheerio(rawItems, key) {
  var items = [];
  var list = rawItems || [];
  for (var n = 0; n < list.length; n++) items.push(__cheerioItem(list[n]));
  if (!key && items.length && items[0].k) key = items[0].k;

  function paths() {
    var out = [];
    for (var i = 0; i < items.length; i++) {
      if (items[i] && items[i].p) out.push(items[i].p);
    }
    return out;
  }
  function itemKey() {
    if (key) return key;
    for (var i = 0; i < items.length; i++) {
      if (items[i] && items[i].k) return items[i].k;
    }
    return '';
  }

  var sel = {
    __isCheerio: true,
    __items: items,
    __key: key,
    __paths: paths,
    length: items.length
  };
  sel.each = function (fn) {
    for (var i = 0; i < items.length; i++) {
      if (fn.call(items[i], i, items[i]) === false) break;
    }
    return sel;
  };
  sel.map = function (fn) {
    var out = [];
    for (var i = 0; i < items.length; i++) {
      var v = fn.call(items[i], i, items[i]);
      if (v === null || v === undefined) continue;
      if (Array.isArray(v)) out = out.concat(v);
      else out.push(v);
    }
    out.get = function (index) {
      if (index === undefined) return out.slice();
      var idx = index < 0 ? out.length + index : index;
      return out[idx];
    };
    out.toArray = function () { return out.slice(); };
    out.toString = function () { return out.join(''); };
    return out;
  };
  sel.get = function (index) {
    if (index === undefined) return items.slice();
    var i = index < 0 ? items.length + index : index;
    return items[i];
  };
  sel.toArray = function () { return items.slice(); };
  sel.eq = function (index) {
    var i = index < 0 ? items.length + index : index;
    var one = i >= 0 && i < items.length ? [items[i]] : [];
    return __makeCheerio(one, itemKey());
  };
  sel.first = function () { return sel.eq(0); };
  sel.last = function () { return sel.eq(-1); };
  sel.find = function (selector) {
    if (!items.length) return __makeCheerio([], itemKey());
    var res = __htmlCall({op: 'select', key: itemKey(), paths: paths(), selector: String(selector)});
    return __makeCheerio(res.items || [], res.key || itemKey());
  };
  sel.children = function (selector) {
    if (!items.length) return __makeCheerio([], itemKey());
    var res = __htmlCall({
      op: 'children',
      key: itemKey(),
      paths: paths(),
      selector: selector ? String(selector) : ''
    });
    return __makeCheerio(res.items || [], res.key || itemKey());
  };
  sel.parent = function (selector) {
    if (!items.length) return __makeCheerio([], itemKey());
    var res = __htmlCall({
      op: 'parent',
      key: itemKey(),
      paths: paths(),
      selector: selector ? String(selector) : ''
    });
    return __makeCheerio(res.items || [], res.key || itemKey());
  };
  sel.text = function () {
    var s = '';
    for (var i = 0; i < items.length; i++) s += (items[i].text || '');
    return s;
  };
  sel.html = function () {
    if (!items.length) return null;
    return items[0].html || '';
  };
  sel.outerHtml = function () {
    if (!items.length) return null;
    return items[0].outer || '';
  };
  sel.attr = function (name) {
    if (!items.length) return undefined;
    var attrs = items[0].attrs || items[0].attribs || {};
    var want = String(name).toLowerCase();
    for (var k in attrs) {
      if (Object.prototype.hasOwnProperty.call(attrs, k) && k.toLowerCase() === want) return attrs[k];
    }
    return undefined;
  };
  sel.props = function (name) { return sel.attr(name); };
  sel.data = function (name) {
    var k = String(name).replace(/[A-Z]/g, function (m) { return '-' + m.toLowerCase(); });
    return sel.attr('data-' + k);
  };
  sel.val = function () { return sel.attr('value'); };
  sel.hasClass = function (cls) {
    var c = ' ' + (sel.attr('class') || '') + ' ';
    return c.indexOf(' ' + cls + ' ') >= 0;
  };
  sel.is = function (selector) {
    if (!items.length) return false;
    var res = __htmlCall({op: 'is', key: itemKey(), paths: paths(), selector: String(selector)});
    return !!res.matched;
  };
  sel.toString = function () { return sel.outerHtml() || ''; };
  for (var i = 0; i < items.length; i++) sel[i] = items[i];
  return sel;
}

function __loadCheerio(htmlText) {
  var state = {html: String(htmlText == null ? '' : htmlText), key: ''};
  function ensureKey() {
    if (!state.key) {
      var opened = __htmlCall({op: 'open', html: state.html});
      state.key = opened.key || '';
    }
    return state.key;
  }
  function wrapContext(context) {
    if (context && context.__isCheerio) return context;
    if (context && context.p) return __makeCheerio([context], context.k || ensureKey());
    if (typeof context === 'string') {
      var res = __htmlCall({op: 'select', key: ensureKey(), selector: context});
      return __makeCheerio(res.items || [], ensureKey());
    }
    return __makeCheerio([], ensureKey());
  }
  function api(selector, context) {
    if (selector === null || selector === undefined) return __makeCheerio([], ensureKey());
    if (selector && selector.__isCheerio) return selector;
    if (Array.isArray(selector)) return __makeCheerio(selector, ensureKey());
    if (typeof selector === 'object' && selector.p) {
      return __makeCheerio([selector], selector.k || ensureKey());
    }
    if (typeof selector === 'string') {
      var text = selector.trim();
      if (text.charAt(0) === '<') {
        var frag = __htmlCall({op: 'fragment', fragment: text});
        return __makeCheerio(frag.items || [], frag.key || ensureKey());
      }
      if (context) return wrapContext(context).find(text);
      var res = __htmlCall({op: 'select', key: ensureKey(), selector: text});
      return __makeCheerio(res.items || [], ensureKey());
    }
    return __makeCheerio([], ensureKey());
  }
  api.html = function (selector) {
    if (selector === undefined || selector === null) {
      var r = __htmlCall({op: 'documentHtml', key: ensureKey()});
      return r.value || state.html;
    }
    return api(selector).outerHtml();
  };
  api.text = function (selector) {
    if (selector === undefined || selector === null) return api('body').text();
    return api(selector).text();
  };
  api.root = function () {
    var r = __htmlCall({op: 'root', key: ensureKey()});
    return __makeCheerio(r.items || [], ensureKey());
  };
  return api;
}

var cheerio = {
  load: function (html, options) { return __loadCheerio(html); }
};
cheerio.default = cheerio;
globalThis.cheerio = globalThis.cheerio || cheerio;

globalThis.require = function (name) {
  var n = String(name == null ? '' : name).toLowerCase();
  if (n.indexOf('cheerio') >= 0) return globalThis.cheerio;
  if (n.indexOf('crypto-js') >= 0 || n.indexOf('cryptojs') >= 0) return globalThis.CryptoJS;
  throw new Error('缺少 JS 模块：' + name + '（本机 JS 引擎仅内置了 cheerio / crypto-js 兼容层）');
};

// ---------------------------------------------------------------- Hiker pdfh/pdfa/pd

var __HIKER_NOADD = /:eq|:lt|:gt|:first|:last|:not|:even|:odd|:has|:contains|:matches|:empty|^body$|^#/;

function __hikerParseToJq(parse, first) {
  parse = String(parse == null ? '' : parse).trim();
  if (parse.indexOf('&&') >= 0) {
    var parts = parse.split('&&');
    var out = [];
    for (var i = 0; i < parts.length; i++) {
      var psList = parts[i].split(' ');
      var ps = psList[psList.length - 1];
      if (!__HIKER_NOADD.test(ps)) {
        if (!first && i >= parts.length - 1) out.push(parts[i]);
        else out.push(parts[i] + ':eq(0)');
      } else {
        out.push(parts[i]);
      }
    }
    return out.join(' ');
  }
  var psList2 = parse.split(' ');
  var ps2 = psList2[psList2.length - 1];
  if (!__HIKER_NOADD.test(ps2) && first) return parse + ':eq(0)';
  return parse;
}

function __hikerParseInfo(token) {
  var excludes = [];
  var index = 0;
  var hasEq = false;
  var rule = token;
  if (token.indexOf(':eq') >= 0) {
    var pieces = token.split(':eq');
    rule = pieces[0];
    var pos = pieces.slice(1).join(':eq');
    if (rule.indexOf('--') >= 0) {
      var ra = rule.split('--');
      rule = ra[0];
      excludes = excludes.concat(ra.slice(1));
    } else if (pos.indexOf('--') >= 0) {
      var pa = pos.split('--');
      pos = pa[0];
      excludes = excludes.concat(pa.slice(1));
    }
    hasEq = true;
    var m = /^(-?\d+)/.exec(pos.replace(/^\(/, ''));
    if (m) index = parseInt(m[1], 10);
  } else if (token.indexOf('--') >= 0) {
    var ta = token.split('--');
    rule = ta[0];
    excludes = excludes.concat(ta.slice(1));
  }
  return {sel: rule, eq: hasEq ? index : null, excludes: excludes};
}

function __hikerSteps(parse, first) {
  var jq = __hikerParseToJq(parse, first);
  var tokens = jq.split(/\s+/);
  var steps = [];
  for (var i = 0; i < tokens.length; i++) {
    if (!tokens[i]) continue;
    var info = __hikerParseInfo(tokens[i]);
    if (!info.sel && info.eq === null) continue;
    steps.push(info);
  }
  return steps;
}

function __hikerSelect(html, parse, first) {
  var steps = __hikerSteps(parse, first);
  if (!steps.length) return [];
  var args = {op: 'select', steps: steps};
  if (typeof html === 'string') {
    args.html = html;
  } else if (html && html.__isCheerio) {
    if (!html.length) return [];
    args.key = html.__key || (html.__items[0] && html.__items[0].k) || '';
    args.paths = html.__paths();
  } else if (html && typeof html === 'object' && html.p) {
    args.key = html.k || '';
    args.paths = [html.p];
  } else {
    return [];
  }
  var res = __htmlCall(args);
  return res.items || [];
}

function __parseHikerText(text) {
  var s = String(text == null ? '' : text);
  s = s.replace(/\s+/g, ' ').replace(/^\s+/, '').trim();
  return s;
}

function __hikerDocHtml(html) {
  if (typeof html === 'string') {
    var res = __htmlCall({op: 'documentHtml', html: html});
    return res.value || '';
  }
  if (html && html.__isCheerio) return html.outerHtml() || '';
  if (html && typeof html === 'object' && html.p) return html.outer || '';
  return '';
}

function __urljoin(base, rel) {
  rel = String(rel == null ? '' : rel).trim();
  if (!rel) return '';
  if (/^(https?:|ftp:|magnet:|thunder:|ws:|wss:|data:|blob:)/i.test(rel)) return rel;
  if (rel.indexOf('//') === 0) {
    var pm = /^([a-z][a-z0-9+.-]*:)/i.exec(String(base || ''));
    return (pm ? pm[1] : 'https:') + rel;
  }
  if (!base) return rel;
  var b = String(base);
  try {
    if (typeof URL === 'function') {
      var u = new URL(rel, b);
      if (u && u.href) return u.href;
    }
  } catch (e) {}
  var baseNoHash = b.split('#')[0];
  if (rel.charAt(0) === '/') {
    var hm = /^([a-z][a-z0-9+.-]*:\/\/[^\/]+)/i.exec(baseNoHash);
    if (hm) return hm[1] + rel;
  }
  if (rel.charAt(0) === '?') return baseNoHash.split('?')[0] + rel;
  return baseNoHash.replace(/[^\/]*$/, '') + rel;
}

function __hikerExtractAttr(item, option, baseUrl) {
  var result = '';
  var options = String(option || '').split('||');
  for (var i = 0; i < options.length; i++) {
    var name = options[i].trim();
    if (!name) continue;
    var attrs = item.attrs || item.attribs || {};
    var want = name.toLowerCase();
    result = '';
    for (var key in attrs) {
      if (Object.prototype.hasOwnProperty.call(attrs, key) && key.toLowerCase() === want) {
        result = String(attrs[key]);
        break;
      }
    }
    if (name.toLowerCase().indexOf('style') >= 0 && result.indexOf('url(') >= 0) {
      var m = /url\(([^)]*)\)/.exec(result);
      if (m) {
        result = m[1].replace(/^['"]/, '').replace(/['"]$/, '');
      }
    }
    if (result && baseUrl) {
      var needJoin = /(url|src|href|-original|-src|-play|-url|style)$/.test(name) ||
        /^(data-|url-|src-)/.test(name);
      var special = /^(ftp|magnet|thunder|ws):/.test(result);
      if (needJoin && !special) {
        var idx = result.indexOf('http');
        if (idx >= 0) result = result.slice(idx);
        else result = __urljoin(baseUrl, result);
      }
    }
    if (result) break;
  }
  return result;
}

function pdfh(html, parse, baseUrl) {
  try {
    if (!html || !parse) return '';
    parse = String(parse).trim();
    if (!parse) return '';
    if (parse === 'body&&Text' || parse === 'Text') {
      var bodies = __hikerSelect(html, 'body', true);
      var allText = '';
      for (var i = 0; i < bodies.length; i++) allText += (bodies[i].text || '');
      return __parseHikerText(allText);
    }
    if (parse === 'body&&Html' || parse === 'Html') {
      return __hikerDocHtml(html);
    }
    var option = '';
    var parseBody = parse;
    if (parse.indexOf('&&') >= 0) {
      var parts = parse.split('&&');
      option = parts[parts.length - 1].trim();
      parseBody = parts.slice(0, -1).join('&&');
    }
    var items = __hikerSelect(html, parseBody, true);
    if (!items.length) return '';
    if (!option) {
      var outer = '';
      for (var j = 0; j < items.length; j++) outer += (items[j].outer || '');
      return outer;
    }
    if (option === 'Text' || option === 'text') {
      var text = '';
      for (var k = 0; k < items.length; k++) text += (items[k].text || '');
      return __parseHikerText(text);
    }
    if (option === 'Html' || option === 'html') {
      return items[0].html || '';
    }
    return __hikerExtractAttr(__cheerioItem(items[0]), option, baseUrl || '');
  } catch (e) {
    return '';
  }
}

function pdfa(html, parse) {
  try {
    if (!html || !parse) return [];
    var items = __hikerSelect(html, String(parse).trim(), false);
    var out = [];
    for (var i = 0; i < items.length; i++) out.push(items[i].outer || '');
    return out;
  } catch (e) {
    return [];
  }
}

function pd(html, parse, baseUrl) {
  var base = baseUrl;
  if (!base) {
    try {
      if (typeof MY_URL !== 'undefined' && MY_URL) base = MY_URL;
    } catch (e) {}
  }
  return pdfh(html, parse, base || '');
}

globalThis.pdfh = globalThis.pdfh || pdfh;
globalThis.pdfa = globalThis.pdfa || pdfa;
globalThis.pd = globalThis.pd || pd;
globalThis.jsp = globalThis.jsp || {pdfh: pdfh, pdfa: pdfa, pd: pd};
        """.trimIndent()

        /** Normalizes the three script shapes and bridges actions. */
        private val SETUP = """
            if (typeof globalThis.__spiderObj === 'undefined' &&
                typeof globalThis.__jsEvalReturn === 'function') {
              globalThis.__spiderObj = globalThis.__jsEvalReturn();
            }
            globalThis.__spiderFn = function (name) {
              var sp = globalThis.__spiderObj;
              if (sp && typeof sp[name] === 'function') return sp[name].bind(sp);
              if (typeof globalThis[name] === 'function') return globalThis[name];
              return null;
            };
            globalThis.__initSpider = async function (ext) {
              var fn = __spiderFn('init');
              if (!fn) return '';
              var arg = ext;
              if (typeof ext === 'string' && ext.trim().charAt(0) === '{') {
                try { arg = JSON.parse(ext); } catch (e) {}
              }
              await fn(arg);
              return '';
            };
            globalThis.__dispatch = async function (action, argsJson) {
              var args = JSON.parse(argsJson || '{}');
              var result;
              if (action === 'home') {
                var fn = __spiderFn('home');
                if (!fn) throw new Error('JS 脚本没有 home 入口');
                result = await fn(true);
                var vodFn = __spiderFn('homeVod');
                if (vodFn) {
                  try {
                    var vod = await vodFn();
                    var homeObj = typeof result === 'string' ? JSON.parse(result || '{}') : (result || {});
                    var vodObj = typeof vod === 'string' ? JSON.parse(vod || '{}') : (vod || {});
                    if ((!homeObj.list || !homeObj.list.length) && vodObj.list) homeObj.list = vodObj.list;
                    result = homeObj;
                  } catch (e) {}
                }
              } else if (action === 'homeVideo') {
                var fn2 = __spiderFn('homeVod');
                result = fn2 ? await fn2() : '';
              } else if (action === 'category') {
                var extend = {};
                if (args.ext) { try { extend = JSON.parse(args.ext); } catch (e) {} }
                result = await __spiderFn('category')(args.tid || '', args.pg || '1', true, extend);
              } else if (action === 'detail') {
                var detailFn = __spiderFn('detail');
                if (detailFn) {
                  result = await detailFn(args.ids || '');
                } else {
                  var detailContentFn = __spiderFn('detailContent');
                  if (!detailContentFn) throw new Error('JS 脚本没有 detail 入口');
                  result = await detailContentFn([args.ids || '']);
                }
              } else if (action === 'search') {
                result = await __spiderFn('search')(args.wd || '', false, args.pg || '1');
              } else if (action === 'play') {
                result = await __spiderFn('play')(args.flag || '', args.id || '', args.vipFlags || []);
              } else {
                throw new Error('unknown spider action ' + action);
              }
              if (result === null || result === undefined) return '';
              return typeof result === 'string' ? result : JSON.stringify(result);
            };
            globalThis.__dispatchProxy = async function (argsJson) {
              var args = JSON.parse(argsJson || '{}');
              var fn = __spiderFn('proxy');
              if (!fn) fn = __spiderFn('localProxy');
              if (!fn) throw new Error('JS 脚本没有 proxy 入口');
              var result = await fn(args);
              if (result === null || result === undefined) return '';
              return typeof result === 'string' ? result : JSON.stringify(result);
            };
        """.trimIndent()
    }
}
