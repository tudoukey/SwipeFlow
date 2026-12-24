package com.tudoukey.swipeflow

import android.util.Base64
import com.github.catvod.crawler.Spider
import org.json.JSONArray
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.io.OutputStream
import java.lang.reflect.Method
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.URLDecoder
import java.nio.charset.StandardCharsets
import java.util.Locale
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.ThreadFactory
import java.util.concurrent.atomic.AtomicInteger

/**
 * Built-in loopback HTTP proxy for TVBox type-3 spiders (JAR / JS / PY).
 *
 * Spiders often hand the player URLs like
 * `http://127.0.0.1:<port>/proxy?do=jar&siteKey=<key>&...` whose response is
 * produced by the spider itself (signing, decryption, range pass-through).
 * This server binds an ephemeral port on 127.0.0.1 only and dispatches each
 * request to the matching loaded spider, reimplementing the routing surface
 * of FongMi/TV's local proxy without adding a third-party HTTP server.
 *
 * Requests are handled on a dedicated daemon thread pool so slow streams
 * never block the single spider thread in [TvBoxSpiderPlugin].
 */
object TvBoxLocalProxyServer {

    private const val HOST = "127.0.0.1"
    private const val CONNECTION_TIMEOUT_MS = 15_000
    private const val STREAM_BUFFER = 64 * 1024
    private const val CRLF = "\r\n"

    /** Optional crash/log sink supplied by [TvBoxSpiderPlugin]. */
    @JvmStatic
    var logger: ((String, Throwable) -> Unit)? = null

    private val jarSpiders = ConcurrentHashMap<String, Spider>()
    private val jarProxies = ConcurrentHashMap<String, Method>()
    private val jarLoaders = ConcurrentHashMap<String, ClassLoader>()
    private val jsSpiders = ConcurrentHashMap<String, TvBoxJsSpider>()
    private val pySpiders = ConcurrentHashMap<String, TvBoxPySpider>()

    private var serverSocket: ServerSocket? = null
    private var executor: ExecutorService? = null
    private var port: Int = 0

    // ------------------------------------------------------------ lifecycle

    /** Starts the loopback server on first use and returns its real port. */
    @JvmStatic
    @Synchronized
    fun ensureStarted(): Int {
        val current = serverSocket
        if (current != null && !current.isClosed && port > 0) return port
        val socket = ServerSocket(0, 50, InetAddress.getByName(HOST))
        val counter = AtomicInteger(0)
        val pool = Executors.newCachedThreadPool(object : ThreadFactory {
            override fun newThread(runnable: Runnable): Thread =
                Thread(runnable, "tvbox-proxy-${counter.incrementAndGet()}").apply { isDaemon = true }
        })
        serverSocket = socket
        executor = pool
        port = socket.localPort
        Thread({ acceptLoop(socket, pool) }, "tvbox-proxy-accept").apply { isDaemon = true }.start()
        return port
    }

    /** Stops the listener; registrations are cleared separately. */
    @JvmStatic
    @Synchronized
    fun stop() {
        port = 0
        runCatching { serverSocket?.close() }
        serverSocket = null
        runCatching { executor?.shutdownNow() }
        executor = null
    }

    @JvmStatic
    @Synchronized
    fun clearRegistrations() {
        jarSpiders.clear()
        jarProxies.clear()
        jarLoaders.clear()
        jsSpiders.clear()
        pySpiders.clear()
    }

    // --------------------------------------------------------- registration

    @JvmStatic
    fun registerJar(siteKey: String, loader: ClassLoader, proxy: Method?) {
        if (siteKey.isEmpty()) return
        jarLoaders[siteKey] = loader
        if (proxy != null) jarProxies[siteKey] = proxy
    }

    @JvmStatic
    fun registerJarSpider(siteKey: String, spider: Spider) {
        if (siteKey.isEmpty()) return
        jarSpiders[siteKey] = spider
    }

    @JvmStatic
    fun registerJs(siteKey: String, spider: TvBoxJsSpider) {
        if (siteKey.isEmpty()) return
        jsSpiders[siteKey] = spider
    }

    @JvmStatic
    fun registerPy(siteKey: String, spider: TvBoxPySpider) {
        if (siteKey.isEmpty()) return
        pySpiders[siteKey] = spider
    }

    // -------------------------------------------------------------- accept

    private fun acceptLoop(server: ServerSocket, pool: ExecutorService) {
        while (!server.isClosed) {
            val client = try {
                server.accept()
            } catch (e: Throwable) {
                break
            }
            try {
                pool.execute { handleClient(client) }
            } catch (e: Throwable) {
                runCatching { client.close() }
            }
        }
    }

    private fun handleClient(socket: Socket) {
        var responseStream: InputStream? = null
        try {
            socket.soTimeout = CONNECTION_TIMEOUT_MS
            socket.use { client ->
                val input = BufferedInputStream(client.getInputStream())
                val output = BufferedOutputStream(client.getOutputStream())
                val requestLine = readLine(input)
                if (requestLine == null || requestLine.isEmpty()) return
                val headers = LinkedHashMap<String, String>()
                while (true) {
                    val line = readLine(input) ?: break
                    if (line.isEmpty()) break
                    val colon = line.indexOf(':')
                    if (colon <= 0) continue
                    val name = line.substring(0, colon).trim()
                    val value = line.substring(colon + 1).trim()
                    if (name.isNotEmpty()) headers[name] = value
                }
                val parts = requestLine.split(' ')
                val method = (parts.getOrNull(0) ?: "GET").uppercase(Locale.ROOT)
                val target = parts.getOrNull(1) ?: "/"
                val pathAndQuery = target.substringBefore('#')
                val path = pathAndQuery.substringBefore('?')
                val query = pathAndQuery.substringAfter('?', "")

                if (path != "/proxy" && !path.startsWith("/proxy/")) {
                    writeSimple(output, 404, "Not Found", "text/plain; charset=utf-8", false)
                    return
                }
                if (method != "GET" && method != "HEAD") {
                    writeSimple(output, 405, "Method Not Allowed", "text/plain; charset=utf-8", false, "Allow" to "GET, HEAD")
                    return
                }
                val params = parseQuery(query)
                // Mirror FongMi: expose request headers to the spider too
                // (lower-case names, query parameters keep precedence).
                for ((name, value) in headers) {
                    val lower = name.lowercase(Locale.ROOT)
                    if (!params.containsKey(lower)) params[lower] = value
                }
                try {
                    val response = dispatch(params)
                    responseStream = response.stream
                    writeResponse(output, response, method == "HEAD")
                } catch (e: Throwable) {
                    logger?.invoke("本地代理处理失败", e)
                    val message = e.message?.takeIf { it.isNotBlank() } ?: e.javaClass.simpleName
                    writeSimple(output, 502, "Bad Gateway", "text/plain; charset=utf-8", method == "HEAD", "X-TV-Proxy-Error" to "1", body = message)
                }
            }
        } catch (e: Throwable) {
            // Client disconnect / timeout while reading or writing: just drop it.
            logger?.invoke("本地代理连接中断", e)
        } finally {
            if (responseStream != null) runCatching { responseStream?.close() }
            runCatching { socket.close() }
        }
    }

    private fun readLine(input: InputStream): String? {
        val buffer = ByteArrayOutputStream()
        while (true) {
            val b = input.read()
            if (b == -1) return if (buffer.size() > 0) buffer.toString("UTF-8") else null
            if (b == '\n'.code) return buffer.toString("UTF-8").trimEnd('\r')
            buffer.write(b)
            if (buffer.size() > 128 * 1024) return buffer.toString("UTF-8").trimEnd('\r')
        }
    }

    private fun parseQuery(query: String): LinkedHashMap<String, String> {
        val out = LinkedHashMap<String, String>()
        if (query.isEmpty()) return out
        for (part in query.split('&')) {
            if (part.isEmpty()) continue
            val index = part.indexOf('=')
            val rawKey = if (index < 0) part else part.substring(0, index)
            val rawValue = if (index < 0) "" else part.substring(index + 1)
            val key = decodeQueryComponent(rawKey)
            if (key.isEmpty()) continue
            out[key] = decodeQueryComponent(rawValue)
        }
        return out
    }

    private fun decodeQueryComponent(value: String): String = try {
        URLDecoder.decode(value, "UTF-8")
    } catch (e: Throwable) {
        value
    }

    // ------------------------------------------------------------- routing

    private fun dispatch(params: Map<String, String>): ProxyResponse {
        val action = params["do"]?.lowercase(Locale.ROOT) ?: ""
        val siteKey = params["siteKey"]?.takeIf { it.isNotEmpty() }
        when (action) {
            "js" -> {
                val spider = siteKey?.let { jsSpiders[it] }
                    ?: return ProxyResponse.error(404, "没有找到 JS 爬虫（siteKey=${siteKey ?: ""}）")
                return adapt(spider.proxy(params))
            }
            "py" -> {
                val spider = siteKey?.let { pySpiders[it] }
                    ?: return ProxyResponse.error(404, "没有找到 PY 爬虫（siteKey=${siteKey ?: ""}）")
                return adapt(spider.proxy(params))
            }
            "jar" -> {
                if (siteKey != null) {
                    jarRoute(siteKey, params)?.let { return it }
                } else {
                    invokeAnyJarProxy(params)?.let { return adapt(it) }
                }
            }
        }
        // Fallback: a siteKey is given (or do is absent) and the matching
        // spider may be any of the three runtimes.
        if (siteKey != null) {
            jarRoute(siteKey, params)?.let { return it }
            jsSpiders[siteKey]?.let { return adapt(it.proxy(params)) }
            pySpiders[siteKey]?.let { return adapt(it.proxy(params)) }
        }
        if (action.isEmpty() || action == "jar") {
            invokeAnyJarProxy(params)?.let { return adapt(it) }
        }
        return ProxyResponse.error(404, "没有可用于该请求的代理爬虫")
    }

    /** Tries the site's JAR Spider.proxy first, then its JAR Proxy.proxy. */
    private fun jarRoute(siteKey: String, params: Map<String, String>): ProxyResponse? {
        val spider = jarSpiders[siteKey]
        if (spider != null) {
            val result = try {
                spider.proxy(params)
            } catch (e: Throwable) {
                logger?.invoke("JAR 爬虫 proxy 调用失败", e)
                null
            }
            if (result != null) return adapt(result)
        }
        val method = jarProxies[siteKey] ?: return null
        val result = invokeProxy(method, params) ?: return null
        return adapt(result)
    }

    private fun invokeAnyJarProxy(params: Map<String, String>): Any? {
        for (method in jarProxies.values) {
            val result = invokeProxy(method, params)
            if (result != null) return result
        }
        return null
    }

    private fun invokeProxy(method: Method, params: Map<String, String>): Any? = try {
        method.invoke(null, params)
    } catch (e: Throwable) {
        logger?.invoke("JAR Proxy.proxy 调用失败", e)
        null
    }

    // ------------------------------------------------------- response shapes

    private data class ProxyResponse(
        val code: Int,
        val mime: String,
        val bytes: ByteArray? = null,
        val stream: InputStream? = null,
        val headers: Map<String, String> = emptyMap(),
    ) {
        companion object {
            fun error(code: Int, message: String): ProxyResponse = ProxyResponse(
                code = code,
                mime = "text/plain; charset=utf-8",
                bytes = message.toByteArray(StandardCharsets.UTF_8),
                headers = mapOf("X-TV-Proxy-Error" to "1"),
            )
        }
    }

    private fun adapt(result: Any?): ProxyResponse {
        if (result == null) return ProxyResponse.error(502, "代理爬虫没有返回内容")
        return when (result) {
            is ProxyResponse -> result
            is Array<*> -> adaptArray(result)
            is InputStream -> ProxyResponse(200, "application/octet-stream", stream = result)
            is ByteArray -> ProxyResponse(200, "application/octet-stream", bytes = result)
            is JSONObject -> adaptJsonObject(result)
            is Map<*, *> -> adaptMap(result)
            is JSONArray -> adaptArray(result.toObjectArray())
            is String -> adaptString(result)
            else -> ProxyResponse(200, "text/plain; charset=utf-8", bytes = result.toString().toByteArray(StandardCharsets.UTF_8))
        }
    }

    private fun adaptString(text: String): ProxyResponse {
        val trimmed = text.trim()
        if (trimmed.startsWith("{") || trimmed.startsWith("[")) {
            try {
                return if (trimmed.startsWith("{")) adaptJsonObject(JSONObject(trimmed))
                else adaptArray(JSONArray(trimmed).toObjectArray())
            } catch (e: Throwable) {
                // Not valid JSON: treat as plain body text.
            }
        }
        return ProxyResponse(200, "text/plain; charset=utf-8", bytes = text.toByteArray(StandardCharsets.UTF_8))
    }

    private fun JSONArray.toObjectArray(): Array<Any?> {
        val out = arrayOfNulls<Any?>(length())
        for (i in 0 until length()) out[i] = opt(i)
        return out
    }

    private fun adaptArray(array: Array<*>): ProxyResponse {
        if (array.isEmpty()) return ProxyResponse.error(502, "代理返回为空数组")
        if (array.size == 1) return adaptBody(array[0], 200, "")
        if (array.size == 2) {
            val first = array[0]
            val second = array[1]
            val code = toCodeOrNull(first)
            return if (code != null) adaptBody(second, code, "")
            else adaptBody(second, 200, first?.toString() ?: "")
        }
        val code = toCode(array[0], 200)
        val mime = array[1]?.toString() ?: ""
        val headers = adaptHeaders(array.getOrNull(3))
        val body = array[2]
        return when (body) {
            is InputStream -> ProxyResponse(code, mime.ifBlank { "application/octet-stream" }, stream = body, headers = headers)
            is ByteArray -> ProxyResponse(code, mime.ifBlank { "application/octet-stream" }, bytes = body, headers = headers)
            is String -> ProxyResponse(code, mime.ifBlank { "text/plain; charset=utf-8" }, bytes = body.toByteArray(StandardCharsets.UTF_8), headers = headers)
            is JSONObject -> ProxyResponse(code, mime.ifBlank { "application/json; charset=utf-8" }, bytes = body.toString().toByteArray(StandardCharsets.UTF_8), headers = headers)
            is JSONArray -> ProxyResponse(code, mime.ifBlank { "application/json; charset=utf-8" }, bytes = body.toString().toByteArray(StandardCharsets.UTF_8), headers = headers)
            is Map<*, *> -> ProxyResponse(code, mime.ifBlank { "application/json; charset=utf-8" }, bytes = jsonEncode(body).toByteArray(StandardCharsets.UTF_8), headers = headers)
            is Array<*> -> {
                val list = body.map { (it as? Number)?.toInt()?.and(0xff) ?: it?.toString()?.toIntOrNull()?.and(0xff) ?: 0 }
                val bytes = ByteArray(list.size) { list[it].toByte() }
                ProxyResponse(code, mime.ifBlank { "application/octet-stream" }, bytes = bytes, headers = headers)
            }
            null -> ProxyResponse(code, mime.ifBlank { "text/plain; charset=utf-8" }, bytes = ByteArray(0), headers = headers)
            else -> ProxyResponse(code, mime.ifBlank { "text/plain; charset=utf-8" }, bytes = body.toString().toByteArray(StandardCharsets.UTF_8), headers = headers)
        }
    }

    private fun adaptBody(body: Any?, code: Int, mime: String): ProxyResponse = when (body) {
        null -> ProxyResponse(code, mime.ifBlank { "text/plain; charset=utf-8" }, bytes = ByteArray(0))
        is InputStream -> ProxyResponse(code, mime.ifBlank { "application/octet-stream" }, stream = body)
        is ByteArray -> ProxyResponse(code, mime.ifBlank { "application/octet-stream" }, bytes = body)
        is String -> ProxyResponse(code, mime.ifBlank { "text/plain; charset=utf-8" }, bytes = body.toByteArray(StandardCharsets.UTF_8))
        is JSONObject -> ProxyResponse(code, mime.ifBlank { "application/json; charset=utf-8" }, bytes = body.toString().toByteArray(StandardCharsets.UTF_8))
        is JSONArray -> ProxyResponse(code, mime.ifBlank { "application/json; charset=utf-8" }, bytes = body.toString().toByteArray(StandardCharsets.UTF_8))
        is Map<*, *> -> ProxyResponse(code, mime.ifBlank { "application/json; charset=utf-8" }, bytes = jsonEncode(body).toByteArray(StandardCharsets.UTF_8))
        else -> ProxyResponse(code, mime.ifBlank { "text/plain; charset=utf-8" }, bytes = body.toString().toByteArray(StandardCharsets.UTF_8))
    }

    private fun adaptJsonObject(obj: JSONObject): ProxyResponse = adaptMap(obj.toMap())

    private fun JSONObject.toMap(): LinkedHashMap<String, Any?> {
        val out = LinkedHashMap<String, Any?>()
        val keys = keys()
        while (keys.hasNext()) {
            val key = keys.next()
            out[key] = if (isNull(key)) null else opt(key)
        }
        return out
    }

    private fun adaptMap(raw: Map<*, *>): ProxyResponse {
        val map = LinkedHashMap<String, Any?>()
        for ((key, value) in raw) {
            if (key != null) map[key.toString()] = value
        }
        val code = toCode(firstValue(map, "code", "status"), 200)
        val mime = (firstValue(map, "mime", "contentType", "content_type") as? String)
            ?: (firstValue(map, "mime", "contentType", "content_type")?.toString())
            ?: ""
        val headers = adaptHeaders(firstValue(map, "headers", "header"))
        val base64Value = firstValue(map, "base64")
        val bodyValue = firstValue(map, "content", "body", "data")
        if (base64Value is String && base64Value.isNotBlank()) {
            val bytes = decodeBase64Loose(base64Value)
            if (bytes != null) return ProxyResponse(code, mime.ifBlank { "application/octet-stream" }, bytes = bytes, headers = headers)
        }
        if (base64Value == true && bodyValue is String) {
            val bytes = decodeBase64Loose(bodyValue)
            if (bytes != null) return ProxyResponse(code, mime.ifBlank { "application/octet-stream" }, bytes = bytes, headers = headers)
        }
        if (bodyValue == null && base64Value == null) {
            // Might be a JSON envelope returned by our own hosts.
            return ProxyResponse.error(502, "代理返回缺少内容字段")
        }
        val response = adaptBody(bodyValue, code, mime)
        return if (headers.isEmpty()) response else response.copy(headers = headers)
    }

    private fun firstValue(map: Map<String, Any?>, vararg names: String): Any? {
        for (name in names) {
            if (map.containsKey(name)) return map[name]
        }
        for ((key, value) in map) {
            for (name in names) {
                if (key.equals(name, ignoreCase = true)) return value
            }
        }
        return null
    }

    private fun adaptHeaders(raw: Any?): Map<String, String> {
        if (raw == null) return emptyMap()
        val out = LinkedHashMap<String, String>()
        when (raw) {
            is JSONObject -> {
                val keys = raw.keys()
                while (keys.hasNext()) {
                    val key = keys.next()
                    out[key] = headerValue(raw.opt(key))
                }
            }
            is Map<*, *> -> {
                for ((key, value) in raw) {
                    if (key != null) out[key.toString()] = headerValue(value)
                }
            }
            is JSONArray -> {
                for (i in 0 until raw.length()) {
                    val item = raw.optJSONObject(i) ?: continue
                    val name = item.optString("name").ifBlank { item.optString("key") }
                    if (name.isNotBlank()) out[name] = item.optString("value")
                }
            }
            is Array<*> -> {
                for (item in raw) {
                    if (item is Map<*, *>) {
                        for ((key, value) in item) if (key != null) out[key.toString()] = headerValue(value)
                    }
                }
            }
        }
        return out
    }

    private fun headerValue(value: Any?): String = when (value) {
        null -> ""
        is JSONArray -> (0 until value.length()).map { value.optString(it) }.joinToString(", ")
        is Array<*> -> value.joinToString(", ") { it?.toString() ?: "" }
        is Collection<*> -> value.joinToString(", ") { it?.toString() ?: "" }
        else -> value.toString()
    }

    private fun toCode(value: Any?, fallback: Int): Int = toCodeOrNull(value) ?: fallback

    private fun toCodeOrNull(value: Any?): Int? = when (value) {
        null -> null
        is Number -> value.toInt()
        is String -> value.trim().toIntOrNull()
        else -> null
    }

    private fun decodeBase64Loose(text: String): ByteArray? {
        var cleaned = text.replace(Regex("\\s+"), "").replace('-', '+').replace('_', '/')
        val remainder = cleaned.length % 4
        if (remainder == 2) cleaned += "=="
        else if (remainder == 3) cleaned += "="
        return try {
            Base64.decode(cleaned, Base64.DEFAULT)
        } catch (e: Throwable) {
            try {
                Base64.decode(text, Base64.DEFAULT)
            } catch (t: Throwable) {
                null
            }
        }
    }

    private fun jsonEncode(value: Any?): String = when (value) {
        null -> "null"
        is JSONObject -> value.toString()
        is JSONArray -> value.toString()
        is Map<*, *> -> {
            val obj = JSONObject()
            for ((key, item) in value) if (key != null) obj.put(key.toString(), item ?: JSONObject.NULL)
            obj.toString()
        }
        is Collection<*> -> {
            val arr = JSONArray()
            for (item in value) arr.put(item ?: JSONObject.NULL)
            arr.toString()
        }
        else -> JSONObject.quote(value.toString())
    }

    // -------------------------------------------------------------- writing

    private fun writeSimple(
        out: OutputStream,
        code: Int,
        reason: String,
        mime: String,
        head: Boolean,
        vararg headers: Pair<String, String>,
        body: String = "",
    ) {
        val bytes = body.toByteArray(StandardCharsets.UTF_8)
        val sb = StringBuilder()
        sb.append("HTTP/1.1 ").append(code).append(' ').append(reason).append(CRLF)
        sb.append("Content-Type: ").append(mime).append(CRLF)
        sb.append("Content-Length: ").append(bytes.size).append(CRLF)
        for ((name, value) in headers) sb.append(sanitize(name)).append(": ").append(sanitize(value)).append(CRLF)
        sb.append("Connection: close").append(CRLF).append(CRLF)
        out.write(sb.toString().toByteArray(StandardCharsets.ISO_8859_1))
        if (!head) out.write(bytes)
        out.flush()
    }

    private fun writeResponse(out: OutputStream, response: ProxyResponse, head: Boolean) {
        val mime = response.mime.ifBlank { "application/octet-stream" }
        val sb = StringBuilder()
        sb.append("HTTP/1.1 ").append(response.code).append(' ').append(reasonPhrase(response.code)).append(CRLF)
        sb.append("Content-Type: ").append(sanitize(mime)).append(CRLF)
        val skipped = setOf("content-length", "transfer-encoding", "connection", "content-type")
        for ((name, value) in response.headers) {
            if (name.isBlank() || name.lowercase(Locale.ROOT) in skipped) continue
            sb.append(sanitize(name)).append(": ").append(sanitize(value)).append(CRLF)
        }
        if (response.code >= 400 && response.headers.keys.none { it.equals("X-TV-Proxy-Error", ignoreCase = true) }) {
            sb.append("X-TV-Proxy-Error: 1").append(CRLF)
        }
        val stream = response.stream
        if (stream != null) {
            sb.append("Transfer-Encoding: chunked").append(CRLF)
            sb.append("Connection: close").append(CRLF).append(CRLF)
            out.write(sb.toString().toByteArray(StandardCharsets.ISO_8859_1))
            try {
                if (head) {
                    out.flush()
                    return
                }
                val buffer = ByteArray(STREAM_BUFFER)
                while (true) {
                    val count = stream.read(buffer)
                    if (count < 0) break
                    if (count == 0) continue
                    out.write(Integer.toHexString(count).toByteArray(StandardCharsets.US_ASCII))
                    out.write(CRLF.toByteArray(StandardCharsets.ISO_8859_1))
                    out.write(buffer, 0, count)
                    out.write(CRLF.toByteArray(StandardCharsets.ISO_8859_1))
                    out.flush()
                }
                out.write("0\r\n\r\n".toByteArray(StandardCharsets.ISO_8859_1))
                out.flush()
            } finally {
                runCatching { stream.close() }
            }
        } else {
            val bytes = response.bytes ?: ByteArray(0)
            sb.append("Content-Length: ").append(bytes.size).append(CRLF)
            sb.append("Connection: close").append(CRLF).append(CRLF)
            out.write(sb.toString().toByteArray(StandardCharsets.ISO_8859_1))
            if (!head) out.write(bytes)
            out.flush()
        }
    }

    private fun sanitize(value: String): String = value.replace("\r", "").replace("\n", "")

    private fun reasonPhrase(code: Int): String = when (code) {
        200 -> "OK"
        201 -> "Created"
        204 -> "No Content"
        206 -> "Partial Content"
        301 -> "Moved Permanently"
        302 -> "Found"
        304 -> "Not Modified"
        400 -> "Bad Request"
        401 -> "Unauthorized"
        403 -> "Forbidden"
        404 -> "Not Found"
        405 -> "Method Not Allowed"
        416 -> "Range Not Satisfiable"
        429 -> "Too Many Requests"
        500 -> "Internal Server Error"
        502 -> "Bad Gateway"
        503 -> "Service Unavailable"
        504 -> "Gateway Timeout"
        else -> {
            if (code in 200..299) "OK" else "Proxy Status"
        }
    }
}
