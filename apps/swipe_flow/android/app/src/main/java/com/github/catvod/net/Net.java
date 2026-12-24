package com.github.catvod.net;

import com.github.catvod.crawler.SpiderDebug;
import com.github.catvod.utils.Path;
import com.google.gson.Gson;
import com.google.gson.JsonArray;
import com.google.gson.JsonElement;
import com.google.gson.JsonObject;
import com.google.gson.JsonParser;

import java.io.File;
import java.io.IOException;
import java.io.InterruptedIOException;
import java.io.UncheckedIOException;
import java.net.SocketTimeoutException;
import java.net.URI;
import java.net.UnknownHostException;
import java.nio.charset.Charset;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.Callable;
import java.util.concurrent.CancellationException;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import java.util.function.Consumer;
import java.util.function.Supplier;

import javax.net.ssl.SSLException;

import okhttp3.Call;
import okhttp3.Callback;
import okhttp3.Headers;
import okhttp3.HttpUrl;
import okhttp3.MediaType;
import okhttp3.OkHttpClient;
import okhttp3.Request;
import okhttp3.Response;
import okhttp3.ResponseBody;

/**
 * Catvod network handle spiders call. Keeps the original app helpers
 * ({@code client()} / {@code string(url)}) and adds the FongMi-style
 * request, cache, cookie, batch and download surface on top of the app's
 * OkHttp stack with the TVBox config (trust-all TLS, headers, hosts, proxy).
 */
public class Net implements AutoCloseable {

    public interface Cookies {
        String getCookie(String url);

        boolean setCookie(String url, String cookie);
    }

    public interface Mapper<T, R> {
        R apply(T item, int index) throws Exception;
    }

    private static final Gson GSON = new Gson();

    private final String siteKey;
    private final Cookies cookies;
    private final Map<String, CacheEntry> cache = new ConcurrentHashMap<>();
    private final Map<String, Map<String, String>> memoryCookies = new ConcurrentHashMap<>();
    private final Set<Call> activeCalls = Collections.newSetFromMap(new ConcurrentHashMap<>());
    private volatile boolean closed;

    public Net() {
        this((String) null);
    }

    public Net(String siteKey) {
        this.siteKey = siteKey == null ? "" : siteKey;
        this.cookies = null;
    }

    public Net(Cookies cookies) {
        this(cookies, null);
    }

    public Net(Cookies cookies, String siteKey) {
        this.siteKey = siteKey == null ? "" : siteKey;
        this.cookies = cookies;
    }

    public OkHttpClient client() {
        return OkHttp.client();
    }

    /** Original helper: GET [url] and return the body, "" on failure. */
    public String string(String url) {
        return OkHttp.string(url);
    }

    public String string(String url, Map<String, String> headers) {
        return OkHttp.string(url, headers);
    }

    public Net session() {
        return new Net(cookies, siteKey);
    }

    // ------------------------------------------------------------- cookies

    public String getCookie(String url) {
        if (url == null || url.isEmpty()) return "";
        if (cookies != null) {
            try {
                String value = cookies.getCookie(url);
                if (value != null && !value.isEmpty()) return value;
            } catch (Throwable ignored) {
            }
        }
        try {
            android.webkit.CookieManager manager = cookieManager();
            if (manager != null) {
                String value = manager.getCookie(url);
                if (value != null && !value.isEmpty()) return value;
            }
        } catch (Throwable ignored) {
        }
        return memoryCookieValue(url);
    }

    public boolean setCookie(String url, String value) {
        if (url == null || url.isEmpty() || value == null || value.isEmpty()) return false;
        try {
            HttpUrl parsed = HttpUrl.parse(url);
            if (parsed == null || okhttp3.Cookie.parse(parsed, value) == null) return false;
        } catch (Throwable ignored) {
            return false;
        }
        boolean stored = false;
        if (cookies != null) {
            try {
                stored = cookies.setCookie(url, value);
            } catch (Throwable ignored) {
            }
        }
        try {
            android.webkit.CookieManager manager = cookieManager();
            if (manager != null) {
                manager.setCookie(url, value);
                runCatchingFlush(manager);
                stored = true;
            }
        } catch (Throwable ignored) {
        }
        storeMemoryCookie(url, value);
        return stored || !memoryCookieValue(url).isEmpty();
    }

    private static android.webkit.CookieManager cookieManager() {
        try {
            return android.webkit.CookieManager.getInstance();
        } catch (Throwable e) {
            return null;
        }
    }

    private static void runCatchingFlush(android.webkit.CookieManager manager) {
        try {
            manager.flush();
        } catch (Throwable ignored) {
        }
    }

    private String cookieHost(String url) {
        try {
            URI uri = URI.create(url);
            String host = uri.getHost();
            return host == null ? url : host.toLowerCase(Locale.ROOT);
        } catch (Throwable e) {
            return url;
        }
    }

    private void storeMemoryCookie(String url, String value) {
        String host = cookieHost(url);
        Map<String, String> store = memoryCookies.computeIfAbsent(host, key -> new LinkedHashMap<>());
        synchronized (store) {
            String text = value.trim();
            if (text.regionMatches(true, 0, "set-cookie:", 0, 11)) {
                text = text.substring(11).trim();
            }
            String pair = text.split(";", 2)[0].trim();
            int equals = pair.indexOf('=');
            if (equals <= 0) return;
            String name = pair.substring(0, equals).trim();
            String cookieValue = pair.substring(equals + 1).trim();
            store.put(name, cookieValue);
        }
    }

    private String memoryCookieValue(String url) {
        String host = cookieHost(url);
        Map<String, String> store = memoryCookies.get(host);
        if (store == null) return "";
        synchronized (store) {
            StringBuilder out = new StringBuilder();
            for (Map.Entry<String, String> entry : store.entrySet()) {
                if (out.length() > 0) out.append("; ");
                out.append(entry.getKey()).append('=').append(entry.getValue());
            }
            return out.toString();
        }
    }

    private void saveResponseCookies(String url, Response response) {
        try {
            List<String> lines = response.headers("Set-Cookie");
            for (String line : lines) {
                if (line == null || line.trim().isEmpty()) continue;
                storeMemoryCookie(url, line);
                try {
                    android.webkit.CookieManager manager = cookieManager();
                    if (manager != null) manager.setCookie(url, line);
                } catch (Throwable ignored) {
                }
            }
        } catch (Throwable ignored) {
        }
    }

    // --------------------------------------------------------------- sleep

    public void sleep(long milliseconds) throws InterruptedIOException {
        if (milliseconds <= 0) return;
        try {
            Thread.sleep(milliseconds);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            InterruptedIOException error = new InterruptedIOException("Thread interrupted");
            error.initCause(e);
            throw error;
        }
    }

    // --------------------------------------------------------------- cache

    private static final class CacheEntry {
        final String value;
        final long expiresAt;

        CacheEntry(String value, long expiresAt) {
            this.value = value;
            this.expiresAt = expiresAt;
        }

        boolean valid(long now) {
            return expiresAt <= 0 || expiresAt > now;
        }
    }

    private static long ttlFromOptions(String options, long fallback) {
        if (options == null || options.trim().isEmpty()) return fallback;
        try {
            JsonElement parsed = JsonParser.parseString(options);
            if (parsed.isJsonObject()) {
                JsonElement ttl = parsed.getAsJsonObject().get("ttl");
                if (ttl != null && ttl.isJsonPrimitive() && ttl.getAsJsonPrimitive().isNumber()) {
                    long value = ttl.getAsLong();
                    return Math.max(0, value);
                }
            }
        } catch (Throwable ignored) {
        }
        return fallback;
    }

    public String cached(String key, String options, Callable<String> loader) throws Exception {
        if (loader == null) throw new IllegalArgumentException("Cache loader is required");
        return cachedInternal(key, ttlFromOptions(options, 0), loader);
    }

    public String cached(String key, long ttlMillis, Callable<String> loader) throws Exception {
        if (loader == null) throw new IllegalArgumentException("Cache loader is required");
        return cachedInternal(key, Math.max(0, ttlMillis), loader);
    }

    private String cachedInternal(String key, long ttlMillis, Callable<String> loader) throws Exception {
        String cacheKey = cacheKey(key);
        long now = System.currentTimeMillis();
        CacheEntry entry = cache.get(cacheKey);
        if (entry != null && entry.valid(now)) return entry.value;
        String value = loader.call();
        cache.put(cacheKey, new CacheEntry(value, ttlMillis > 0 ? now + ttlMillis : 0));
        return value;
    }

    public CompletableFuture<String> cachedAsync(String key, String options,
                                                 Supplier<CompletableFuture<String>> loader) {
        if (loader == null) throw new IllegalArgumentException("Cache loader is required");
        String cacheKey = cacheKey(key);
        long ttl = ttlFromOptions(options, 0);
        long now = System.currentTimeMillis();
        CacheEntry entry = cache.get(cacheKey);
        if (entry != null && entry.valid(now)) return CompletableFuture.completedFuture(entry.value);
        return loader.get().thenApply(value -> {
            cache.put(cacheKey, new CacheEntry(value, ttl > 0 ? System.currentTimeMillis() + ttl : 0));
            return value;
        });
    }

    public String peek(String key) {
        CacheEntry entry = cache.get(cacheKey(key));
        if (entry == null || !entry.valid(System.currentTimeMillis())) return "";
        return entry.value;
    }

    public void refresh(String key, String options, Callable<String> loader) {
        if (loader == null) throw new IllegalArgumentException("Cache loader is required");
        String cacheKey = cacheKey(key);
        long ttl = ttlFromOptions(options, 0);
        CompletableFuture.runAsync(() -> {
            try {
                String value = loader.call();
                cache.put(cacheKey, new CacheEntry(value, ttl > 0 ? System.currentTimeMillis() + ttl : 0));
            } catch (Throwable error) {
                SpiderDebug.log(error);
            }
        });
    }

    public void clearCache(String key) {
        cache.remove(cacheKey(key));
    }

    public boolean invalidateCache(String key, String expected) {
        String cacheKey = cacheKey(key);
        CacheEntry entry = cache.get(cacheKey);
        if (entry == null) return false;
        if (expected != null && !expected.equals(entry.value)) return false;
        return cache.remove(cacheKey, entry);
    }

    public void clearCache() {
        cache.clear();
    }

    private String cacheKey(String key) {
        String value = key == null ? "" : key;
        return siteKey.isEmpty() ? value : siteKey + "|" + value;
    }

    // ------------------------------------------------------------ requests

    public String json(String url) {
        return json(url, "{}");
    }

    public String json(String url, String options) {
        String text = jsonText(url, options);
        try {
            JsonParser.parseString(text);
        } catch (Throwable e) {
            throw new IllegalStateException("Response is not valid JSON");
        }
        return text;
    }

    public String jsonText(String url) {
        return jsonText(url, "{}");
    }

    public String jsonText(String url, String options) {
        NetOptions request = NetOptions.from(options);
        if (request.getBuffer() != 0) throw new IllegalArgumentException("JSON requests require text content");
        Result result = request(url, request);
        if (result.error != null) throw new IllegalStateException(result.error);
        int code = ((Number) result.code).intValue();
        if (code < 200 || code >= 300) throw new IllegalStateException("HTTP " + code);
        return result.text(request);
    }

    public String req(String url) {
        return req(url, "{}");
    }

    /** FongMi form: returns a JSON envelope {code, headers, content}. */
    public String req(String url, String optionsJson) {
        NetOptions options = new NetOptions();
        try {
            options = NetOptions.from(optionsJson);
            return request(url, options).json(options);
        } catch (Exception e) {
            return Result.failure(e).json(options);
        }
    }

    public String req(String method, String url, Map<String, String> headers, String body) {
        NetOptions options = NetOptions.text(method == null ? "GET" : method, body, headers, 15000);
        return request(url, options).json(options);
    }

    public Object[] reqParts(String url, String json) {
        NetOptions options = new NetOptions();
        try {
            options = NetOptions.from(json);
            return request(url, options).parts(options);
        } catch (Exception e) {
            return Result.failure(e).parts(options);
        }
    }

    public String ws(String url, String json) {
        NetOptions options = NetOptions.from(json);
        return Result.failure(new UnsupportedOperationException("WebSocket not supported")).json(options);
    }

    public Object[] wsParts(String url, String json) {
        NetOptions options = NetOptions.from(json);
        return Result.failure(new UnsupportedOperationException("WebSocket not supported")).parts(options);
    }

    public String get(String url) {
        return get(url, (Map<String, String>) null);
    }

    public String get(String url, Map<String, String> headers) {
        NetOptions options = NetOptions.text("GET", null, headers, 15000);
        Result result = request(url, options);
        if (result.error != null) throw new IllegalStateException(result.error);
        return result.text(options);
    }

    public String get(String url, int timeout) {
        NetOptions options = NetOptions.text("GET", null, null, timeout);
        Result result = request(url, options);
        if (result.error != null) throw new IllegalStateException(result.error);
        return result.text(options);
    }

    public String post(String url, String body) {
        return post(url, body, null);
    }

    public String post(String url, String body, Map<String, String> headers) {
        NetOptions options = NetOptions.text("POST", body, headers, 15000);
        Result result = request(url, options);
        if (result.error != null) throw new IllegalStateException(result.error);
        return result.text(options);
    }

    public String postJson(String url, String json) {
        return postJson(url, json, null);
    }

    public String postJson(String url, String json, Map<String, String> headers) {
        Map<String, String> values = headers == null ? new LinkedHashMap<String, String>()
                : new LinkedHashMap<String, String>(headers);
        boolean hasContentType = false;
        for (String key : values.keySet()) {
            if (key.equalsIgnoreCase("Content-Type")) {
                hasContentType = true;
                break;
            }
        }
        if (!hasContentType) values.put("Content-Type", "application/json; charset=utf-8");
        NetOptions options = NetOptions.text("POST", json, values, 15000);
        Result result = request(url, options);
        if (result.error != null) throw new IllegalStateException(result.error);
        return result.text(options);
    }

    public Result request(String url, NetOptions options) {
        NetOptions opt = options == null ? new NetOptions() : options;
        Call call = null;
        try {
            checkOpen();
            Request request = NetRequest.build(url, opt, false);
            OkHttpClient client = buildClient(opt);
            call = client.newCall(request);
            activeCalls.add(call);
            try (Response response = call.execute()) {
                saveResponseCookies(url, response);
                ResponseBody body = response.body();
                byte[] bytes = body == null ? new byte[0] : body.bytes();
                return Result.success(response.code(), response.headers(), bytes, true);
            }
        } catch (Throwable error) {
            return Result.failure(error);
        } finally {
            if (call != null) activeCalls.remove(call);
        }
    }

    public CompletableFuture<Result> requestAsync(String url, NetOptions options) {
        NetOptions opt = options == null ? new NetOptions() : options;
        CompletableFuture<Result> future = new CompletableFuture<>();
        try {
            checkOpen();
            Request request = NetRequest.build(url, opt, false);
            OkHttpClient client = buildClient(opt);
            Call call = client.newCall(request);
            activeCalls.add(call);
            call.enqueue(new Callback() {
                @Override
                public void onFailure(Call call, IOException e) {
                    activeCalls.remove(call);
                    future.complete(Result.failure(e));
                }

                @Override
                public void onResponse(Call call, Response response) {
                    try (Response res = response) {
                        activeCalls.remove(call);
                        saveResponseCookies(url, res);
                        ResponseBody body = res.body();
                        byte[] bytes = body == null ? new byte[0] : body.bytes();
                        future.complete(Result.success(res.code(), res.headers(), bytes, true));
                    } catch (Throwable error) {
                        future.complete(Result.failure(error));
                    }
                }
            });
        } catch (Throwable error) {
            future.complete(Result.failure(error));
        }
        return future;
    }

    public void enqueue(String url, NetOptions options, Consumer<Result> complete) {
        requestAsync(url, options).thenAccept(result -> {
            if (complete != null) complete.accept(result);
        });
    }

    private OkHttpClient buildClient(NetOptions options) {
        OkHttpClient.Builder builder = OkHttp.client().newBuilder()
                .followRedirects(options.isRedirect())
                .followSslRedirects(options.isRedirect());
        long timeout = Math.max(1, options.getTimeout());
        builder.connectTimeout(timeout, TimeUnit.MILLISECONDS)
                .readTimeout(timeout, TimeUnit.MILLISECONDS)
                .writeTimeout(timeout, TimeUnit.MILLISECONDS);
        int callTimeout = options.getCallTimeout();
        if (callTimeout > 0) builder.callTimeout(callTimeout, TimeUnit.MILLISECONDS);
        return builder.build();
    }

    // ------------------------------------------------------- map / batch

    public <T, R> List<R> map(List<T> items, Mapper<T, R> mapper) throws Exception {
        return map(items, mapper, 4);
    }

    public <T, R> List<R> map(List<T> items, Mapper<T, R> mapper, int limit) throws Exception {
        if (items == null || mapper == null || limit < 1) throw new IllegalArgumentException("Invalid map options");
        if (items.isEmpty()) return new ArrayList<>();
        final List<R> values = new ArrayList<>(Collections.nCopies(items.size(), null));
        int threads = Math.min(limit, items.size());
        ExecutorService pool = Executors.newFixedThreadPool(threads, runnable -> {
            Thread thread = new Thread(runnable, "tvbox-net-map");
            thread.setDaemon(true);
            return thread;
        });
        try {
            List<Future<?>> futures = new ArrayList<>();
            for (int i = 0; i < items.size(); i++) {
                final int index = i;
                futures.add(pool.submit(() -> {
                    values.set(index, mapper.apply(items.get(index), index));
                    return null;
                }));
            }
            for (Future<?> future : futures) {
                try {
                    future.get();
                } catch (InterruptedException e) {
                    Thread.currentThread().interrupt();
                    throw e;
                } catch (ExecutionException e) {
                    Throwable cause = e.getCause();
                    if (cause instanceof Exception) throw (Exception) cause;
                    if (cause instanceof Error) throw (Error) cause;
                    throw new IllegalStateException(cause);
                }
            }
            return values;
        } finally {
            pool.shutdownNow();
        }
    }

    public Result[] batch(String requests) throws IOException {
        return batch(requests, 4);
    }

    public Result[] batch(String requests, int limit) throws IOException {
        try {
            JsonArray array = JsonParser.parseString(requests).getAsJsonArray();
            List<JsonElement> items = new ArrayList<>();
            for (JsonElement element : array) items.add(element);
            List<Result> results = map(items, (item, index) -> {
                JsonObject obj = item.getAsJsonObject();
                String url = obj.get("url").getAsString();
                JsonElement options = obj.get("options");
                NetOptions opt = NetOptions.from(options == null || options.isJsonNull() ? null : options.toString());
                return request(url, opt);
            }, limit);
            return results.toArray(new Result[0]);
        } catch (IOException e) {
            throw e;
        } catch (Exception e) {
            throw new IOException(e);
        }
    }

    public Object[][] batchParts(String requests, int limit) throws IOException {
        try {
            JsonArray array = JsonParser.parseString(requests).getAsJsonArray();
            List<JsonElement> items = new ArrayList<>();
            for (JsonElement element : array) items.add(element);
            List<Object[]> parts = map(items, (item, index) -> {
                JsonObject obj = item.getAsJsonObject();
                String url = obj.get("url").getAsString();
                JsonElement options = obj.get("options");
                NetOptions opt = NetOptions.from(options == null || options.isJsonNull() ? null : options.toString());
                return request(url, opt).parts(opt);
            }, limit);
            return parts.toArray(new Object[0][]);
        } catch (IOException e) {
            throw e;
        } catch (Exception e) {
            throw new IOException(e);
        }
    }

    // ---------------------------------------------------------- downloads

    public void download(String url, File file) throws IOException {
        download(url, null, file);
    }

    public void download(String url, String json, File file) throws IOException {
        try {
            downloadAsync(url, json, file).get();
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            throw new InterruptedIOException("Thread interrupted");
        } catch (ExecutionException e) {
            if (e.getCause() instanceof IOException) throw (IOException) e.getCause();
            throw new IOException(e.getCause());
        }
    }

    public CompletableFuture<String> downloadAsync(String url, String json, File file) {
        CompletableFuture<String> future = new CompletableFuture<>();
        NetOptions options = NetOptions.from(json);
        File base = Path.cache();
        if (base == null) base = new File(".");
        File target = file.isAbsolute() ? file : new File(base, file.getPath());
        Request request;
        try {
            request = NetRequest.build(url, options, false);
        } catch (Throwable error) {
            future.completeExceptionally(error);
            return future;
        }
        CompletableFuture.runAsync(() -> {
            try {
                Download download = new Download(request, target);
                download.get();
                future.complete(target.getAbsolutePath());
            } catch (Throwable error) {
                future.completeExceptionally(error);
            }
        });
        return future;
    }

    public NetSocket connect(String url, String json, NetSocket.Listener listener) throws IOException {
        NetSocket socket = new NetSocket();
        if (listener != null) listener.accept(socket, new NetSocket.Event("open", null, 101, null, null));
        return socket;
    }

    @Override
    public void close() {
        closed = true;
        cache.clear();
        memoryCookies.clear();
        for (Call call : new ArrayList<>(activeCalls)) {
            try {
                call.cancel();
            } catch (Throwable ignored) {
            }
        }
        activeCalls.clear();
    }

    private void checkOpen() {
        if (closed) throw new IllegalStateException("Network owner closed");
    }

    // ------------------------------------------------------------- Result

    public static final class Result {
        private static final Gson GSON = new Gson();

        public final Object code;
        public final Map<String, Object> headers;
        public final byte[] body;
        public final String error;
        private final boolean http;

        private Result(Object code, Map<String, Object> headers, byte[] body, String error, boolean http) {
            this.code = code;
            this.headers = headers;
            this.body = body;
            this.error = error;
            this.http = http;
        }

        public static Result failure(Throwable error) {
            String message = "Network request failed";
            if (error instanceof SSLException) message = "TLS verification failed";
            else if (isTimeout(error)) message = "Timed out";
            else if (error instanceof InterruptedIOException || error instanceof InterruptedException
                    || error instanceof CancellationException) message = "Canceled";
            else if (error instanceof UnknownHostException) message = "Host resolution failed";
            else if (error instanceof IllegalArgumentException) message = "Invalid request options";
            return failure(error.getClass().getSimpleName() + ": " + message);
        }

        private static boolean isTimeout(Throwable error) {
            return error instanceof SocketTimeoutException
                    || error instanceof InterruptedIOException && "timeout".equals(error.getMessage());
        }

        static Result failure(String error) {
            return new Result("", new LinkedHashMap<>(), new byte[0], error, false);
        }

        static Result success(int code, Headers headers, byte[] body, boolean http) {
            return new Result(code, headers(headers), body, null, http);
        }

        private static Map<String, Object> headers(Headers headers) {
            Map<String, Object> values = new LinkedHashMap<>();
            if (headers == null) return values;
            for (Map.Entry<String, List<String>> entry : headers.toMultimap().entrySet()) {
                values.put(entry.getKey(), entry.getValue().size() == 1 ? entry.getValue().get(0) : entry.getValue());
            }
            return values;
        }

        public String json(NetOptions options) {
            NetOptions opt = options == null ? new NetOptions() : options;
            Map<String, Object> result = metadata();
            result.put("content", content(opt));
            return GSON.toJson(result);
        }

        public Object[] parts(NetOptions options) {
            NetOptions opt = options == null ? new NetOptions() : options;
            return new Object[]{GSON.toJson(metadata()), content(opt)};
        }

        private Map<String, Object> metadata() {
            Map<String, Object> result = new LinkedHashMap<>();
            result.put("code", code);
            result.put("headers", headers);
            if (error != null) result.put("error", error);
            return result;
        }

        private Object content(NetOptions options) {
            if (error != null) return "";
            int buffer = options.getBuffer();
            if (buffer == 0) return text(options);
            if (buffer == 1 || buffer == 3) return body;
            if (buffer == 2) return android.util.Base64.encodeToString(body, android.util.Base64.NO_WRAP);
            return "";
        }

        public String text() {
            return text(new NetOptions());
        }

        private String text(NetOptions options) {
            if (!http) {
                try {
                    return new String(body, Charset.forName(options.getCharset()));
                } catch (Throwable e) {
                    return new String(body, StandardCharsets.UTF_8);
                }
            }
            try {
                ResponseBody response = ResponseBody.create(body, contentType());
                return response.string();
            } catch (Throwable e) {
                try {
                    return new String(body, Charset.forName(options.getCharset()));
                } catch (Throwable ignored) {
                    return new String(body, StandardCharsets.UTF_8);
                }
            }
        }

        private MediaType contentType() {
            for (Map.Entry<String, Object> entry : headers.entrySet()) {
                if (!entry.getKey().equalsIgnoreCase("Content-Type")) continue;
                Object value = entry.getValue();
                if (value instanceof List<?>) {
                    List<?> values = (List<?>) value;
                    if (values.isEmpty()) continue;
                    value = values.get(values.size() - 1);
                }
                return MediaType.parse(String.valueOf(value));
            }
            return null;
        }
    }
}
