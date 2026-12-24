package com.tudoukey.swipeflow

import android.annotation.SuppressLint
import android.content.Context
import android.net.Uri
import android.net.http.SslError
import android.os.Handler
import android.os.Looper
import android.webkit.CookieManager
import android.webkit.SslErrorHandler
import android.webkit.WebChromeClient
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import java.util.Collections
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Background WebView sniffer for TVBox parse=1 web pages and type-0
 * sniff parse rules: loads the page in a hidden WebView, watches its
 * resource requests for an obvious media URL (m3u8/mp4/flv/mpd/...)
 * and reports the first hit together with the playback headers it
 * was requested with.
 *
 * All WebView work runs on the main looper. Every sniff owns one
 * temporary WebView that is destroyed as soon as it hits or times out;
 * [cancelAll] tears down any session still running.
 */
object TvBoxWebSniffer {
    private const val DEFAULT_TIMEOUT_MS = 15_000L
    private const val DEFAULT_UA =
        "Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36"

    private val mainHandler = Handler(Looper.getMainLooper())
    private val active: MutableSet<SniffSession> = Collections.synchronizedSet(HashSet<SniffSession>())

    private val AD_HOST_PARTS = listOf(
        "doubleclick", "googlesyndication", "google-analytics", "googletagmanager",
        "googleadservices", "hm.baidu", "pos.baidu", "cnzz", "51.la", "umeng",
        "growingio", "sensorsdata", "scorecardresearch", "adservice", "adsystem",
        "outbrain", "taboola", "connect.facebook",
    )

    private val STATIC_PATH_EXTS = listOf(
        ".js", ".css", ".png", ".jpg", ".jpeg", ".gif", ".webp", ".svg", ".ico",
        ".woff", ".woff2", ".ttf", ".eot", ".otf", ".json", ".xml", ".html", ".htm",
        ".php", ".asp", ".aspx", ".jsp",
    )

    private val DIRECT_MEDIA_EXTS = listOf(".m3u8", ".mp4", ".flv", ".mpd", ".mkv", ".webm", ".m4s")

    private val MEDIA_KEYWORDS = listOf("m3u8", "playlist", "manifest", "mp4")

    private val NESTED_PARAM_KEYS = setOf(
        "url", "redirect", "redir", "target", "to", "href", "jump", "link", "goto",
    )

    private val DROPPED_REQUEST_HEADERS = setOf(
        "accept-encoding", "connection", "content-length", "host",
        "upgrade-insecure-requests", "transfer-encoding",
    )

    /**
     * Sniffs [url] in a hidden WebView. [onDone] is always called on the
     * main thread with `{ url, headers }` on success, or
     * `{ url: "", headers: {}, message }` on timeout/failure.
     */
    fun sniff(
        ctx: Context,
        url: String,
        headers: Map<String, String>,
        timeoutMs: Long = DEFAULT_TIMEOUT_MS,
        onDone: (Map<String, Any>) -> Unit,
    ) {
        val target = url.trim()
        val effectiveTimeout = if (timeoutMs > 0L) timeoutMs else DEFAULT_TIMEOUT_MS
        if (target.isEmpty() ||
            !(target.startsWith("http://", ignoreCase = true) || target.startsWith("https://", ignoreCase = true))
        ) {
            mainHandler.post {
                runCatching {
                    onDone(
                        mapOf(
                            "url" to "",
                            "headers" to emptyMap<String, String>(),
                            "message" to "要嗅探的地址不是网页地址（${target.take(120)}）",
                        ),
                    )
                }
            }
            return
        }
        // Plugin context is the application context already; fall back
        // safely when a caller hands over a context without one.
        val appContext = ctx.applicationContext ?: ctx
        mainHandler.post {
            val session = SniffSession(appContext, target, headers.toMap(), effectiveTimeout, onDone)
            session.start()
        }
    }

    /** Destroys every sniff WebView still running. */
    fun cancelAll() {
        val sessions = synchronized(active) { active.toList() }
        if (sessions.isEmpty()) return
        mainHandler.post {
            for (session in sessions) session.cancel()
        }
    }

    private fun isCandidateUrl(rawUrl: String, pageUrl: String, forMainFrame: Boolean): Boolean {
        val uri = runCatching { Uri.parse(rawUrl) }.getOrNull() ?: return false
        val scheme = uri.scheme?.lowercase() ?: return false
        if (scheme != "http" && scheme != "https") return false
        val host = uri.host?.lowercase() ?: ""
        if (host.isEmpty() || AD_HOST_PARTS.any { host.contains(it) }) return false
        val path = uri.path?.lowercase() ?: ""
        val hasDirectExt = DIRECT_MEDIA_EXTS.any { path.endsWith(it) }
        // A main-frame request is the page itself (or a redirect of it):
        // only a redirect straight to media counts.
        if (forMainFrame) return hasDirectExt
        // Ignore the page's own document request unless it is media.
        if (rawUrl == pageUrl && !hasDirectExt) return false
        if (STATIC_PATH_EXTS.any { path.endsWith(it) }) return false
        if (hasDirectExt) return true
        val query = uri.query?.lowercase() ?: ""
        if (hasNestedUrlParam(query)) {
            // A wrapper like /click?url=https%3A%2F%2F... is usually an ad
            // jump; only accept it when the path itself looks like media.
            return MEDIA_KEYWORDS.any { path.contains(it) }
        }
        val pathAndQuery = if (query.isEmpty()) path else "$path?$query"
        return MEDIA_KEYWORDS.any { pathAndQuery.contains(it) }
    }

    private fun hasNestedUrlParam(query: String): Boolean {
        if (query.isEmpty()) return false
        for (pair in query.split('&')) {
            val eq = pair.indexOf('=')
            if (eq <= 0) continue
            val key = pair.substring(0, eq)
            if (key !in NESTED_PARAM_KEYS) continue
            val value = pair.substring(eq + 1)
            if (value.startsWith("http://") || value.startsWith("https://") ||
                value.startsWith("http%3a") || value.startsWith("https%3a") ||
                value.startsWith("http%2f") || value.startsWith("https%2f") ||
                value.startsWith("%68%74%74%70")
            ) {
                return true
            }
        }
        return false
    }

    private fun headerIgnoreCase(headers: Map<String, String>, name: String): String? {
        for ((key, value) in headers) {
            if (key.trim().equals(name, ignoreCase = true)) return value
        }
        return null
    }

    private fun putIfAbsentCaseInsensitive(target: MutableMap<String, String>, key: String, value: String) {
        if (value.isBlank()) return
        if (target.keys.any { it.equals(key, ignoreCase = true) }) return
        target[key] = value
    }

    private fun collectHeaders(
        hitUrl: String,
        requestHeaders: Map<String, String>,
        incoming: Map<String, String>,
    ): Map<String, String> {
        val out = LinkedHashMap<String, String>()
        for ((rawKey, value) in requestHeaders) {
            val key = rawKey.trim()
            if (key.isEmpty() || value.isBlank()) continue
            val lower = key.lowercase()
            if (lower in DROPPED_REQUEST_HEADERS || lower.startsWith("sec-")) continue
            out[key] = value
        }
        val cookie = runCatching { CookieManager.getInstance().getCookie(hitUrl) }.getOrNull().orEmpty()
        putIfAbsentCaseInsensitive(out, "Cookie", cookie)
        for ((rawKey, value) in incoming) {
            val key = rawKey.trim()
            if (key.isEmpty() || value.isBlank()) continue
            putIfAbsentCaseInsensitive(out, key, value)
        }
        putIfAbsentCaseInsensitive(out, "User-Agent", DEFAULT_UA)
        return out
    }

    private class SniffSession(
        private val ctx: Context,
        private val targetUrl: String,
        private val incomingHeaders: Map<String, String>,
        private val timeoutMs: Long,
        private val onDone: (Map<String, Any>) -> Unit,
    ) {
        private val handler = Handler(Looper.getMainLooper())
        private val finished = AtomicBoolean(false)
        private var webView: WebView? = null

        private val timeoutRunnable = Runnable {
            finishFailure("嗅探超时（${timeoutMs / 1000}s 未捕获到直链）")
        }

        fun start() {
            val outcome = runCatching { createAndLoad() }
            if (outcome.isFailure) {
                val error = outcome.exceptionOrNull()
                val label = error?.javaClass?.simpleName ?: "未知错误"
                finishFailure("嗅探启动失败（$label）")
            }
        }

        fun cancel() {
            finishFailure("嗅探已取消")
        }

        @SuppressLint("SetJavaScriptEnabled")
        private fun createAndLoad() {
            val cookie = TvBoxWebSniffer.headerIgnoreCase(incomingHeaders, "Cookie")
            if (!cookie.isNullOrBlank()) {
                runCatching { CookieManager.getInstance().setCookie(targetUrl, cookie) }
            }
            val ua = TvBoxWebSniffer.headerIgnoreCase(incomingHeaders, "User-Agent")
                ?.takeIf { it.isNotBlank() }
                ?: TvBoxWebSniffer.DEFAULT_UA
            val view = WebView(ctx)
            webView = view
            view.settings.apply {
                javaScriptEnabled = true
                domStorageEnabled = true
                databaseEnabled = true
                mixedContentMode = WebSettings.MIXED_CONTENT_ALWAYS_ALLOW
                mediaPlaybackRequiresUserGesture = false
                loadsImagesAutomatically = false
                blockNetworkImage = true
                userAgentString = ua
                setSupportZoom(false)
                builtInZoomControls = false
                displayZoomControls = false
            }
            view.setBackgroundColor(android.graphics.Color.TRANSPARENT)
            view.webViewClient = SniffClient()
            view.webChromeClient = WebChromeClient()
            TvBoxWebSniffer.active.add(this)
            handler.postDelayed(timeoutRunnable, timeoutMs)
            val extraHeaders = LinkedHashMap<String, String>()
            for ((rawKey, value) in incomingHeaders) {
                val key = rawKey.trim()
                if (key.isEmpty() || value.isBlank()) continue
                if (key.equals("Cookie", ignoreCase = true) || key.equals("User-Agent", ignoreCase = true)) continue
                extraHeaders[key] = value
            }
            if (extraHeaders.isEmpty()) {
                view.loadUrl(targetUrl)
            } else {
                view.loadUrl(targetUrl, extraHeaders)
            }
        }

        private inner class SniffClient : WebViewClient() {
            override fun shouldInterceptRequest(view: WebView?, request: WebResourceRequest?): WebResourceResponse? {
                if (finished.get()) return null
                val req = request ?: return null
                val requestUrl = req.url?.toString() ?: return null
                val forMainFrame = req.isForMainFrame
                if (!TvBoxWebSniffer.isCandidateUrl(requestUrl, targetUrl, forMainFrame)) return null
                val headerCopy = LinkedHashMap<String, String>()
                runCatching {
                    req.requestHeaders?.forEach { (key, value) ->
                        if (key != null && value != null) headerCopy[key] = value
                    }
                }
                onHit(requestUrl, headerCopy)
                return null
            }

            override fun onReceivedSslError(view: WebView?, sslHandler: SslErrorHandler?, error: SslError?) {
                // Temporary TVBox sniffing WebView only: self-signed certs
                // on player sites must not stall the sniff.
                sslHandler?.proceed()
            }

            override fun onReceivedError(view: WebView?, request: WebResourceRequest?, error: WebResourceError?) {
                if (request?.isForMainFrame == true) {
                    val description = error?.description?.toString()?.takeIf { it.isNotBlank() } ?: "网络错误"
                    finishFailure("页面加载失败（$description）")
                }
            }

            override fun onReceivedHttpError(
                view: WebView?,
                request: WebResourceRequest?,
                errorResponse: WebResourceResponse?,
            ) {
                if (request?.isForMainFrame == true) {
                    val code = errorResponse?.statusCode ?: 0
                    if (code >= 400) finishFailure("页面加载失败（HTTP $code）")
                }
            }
        }

        private fun onHit(hitUrl: String, requestHeaders: Map<String, String>) {
            if (!finished.compareAndSet(false, true)) return
            // shouldInterceptRequest runs on a WebView IO thread; all
            // WebView teardown and the callback belong on the main thread.
            handler.post {
                val merged = runCatching {
                    TvBoxWebSniffer.collectHeaders(hitUrl, requestHeaders, incomingHeaders)
                }.getOrElse { emptyMap() }
                destroyWebView()
                TvBoxWebSniffer.active.remove(this)
                runCatching {
                    onDone(mapOf("url" to hitUrl, "headers" to merged))
                }
            }
        }

        private fun finishFailure(message: String) {
            if (!finished.compareAndSet(false, true)) return
            handler.removeCallbacks(timeoutRunnable)
            destroyWebView()
            TvBoxWebSniffer.active.remove(this)
            runCatching {
                onDone(mapOf("url" to "", "headers" to emptyMap<String, String>(), "message" to message))
            }
        }

        private fun destroyWebView() {
            handler.removeCallbacks(timeoutRunnable)
            val view = webView
            webView = null
            if (view == null) return
            runCatching { view.stopLoading() }
            runCatching { view.loadUrl("about:blank") }
            runCatching { view.webViewClient = WebViewClient() }
            runCatching { view.destroy() }
        }
    }
}
