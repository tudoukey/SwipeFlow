package com.github.catvod.net;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.Proxy;
import java.net.ProxySelector;
import java.net.SocketAddress;
import java.net.URI;
import java.net.URLEncoder;
import java.net.UnknownHostException;
import java.security.SecureRandom;
import java.security.cert.X509Certificate;
import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.TimeUnit;
import java.util.zip.DataFormatException;
import java.util.zip.Inflater;

import javax.net.ssl.HostnameVerifier;
import javax.net.ssl.SSLContext;
import javax.net.ssl.SSLSocketFactory;
import javax.net.ssl.TrustManager;
import javax.net.ssl.X509TrustManager;

import okhttp3.Dns;
import okhttp3.Interceptor;
import okhttp3.MediaType;
import okhttp3.OkHttpClient;
import okhttp3.Request;
import okhttp3.Response;
import okhttp3.ResponseBody;

/**
 * Shared TVBox spider network options, driven by the loaded subscription
 * config's root-level {@code headers}, {@code hosts}, {@code proxy} and
 * {@code doh} and applied only to TVBox spider/interface clients.
 *
 * Besides those per-config rules, every client built through
 * {@link #configure(OkHttpClient.Builder)} trusts all certificates
 * (self-signed/expired source sites), uses 30s connect/read/write
 * timeouts and transparently inflates {@code Content-Encoding: deflate}
 * bodies (raw deflate first, then zlib).
 */
public final class TvBoxNetConfig {

    private TvBoxNetConfig() {
    }

    private static final class HeaderRule {
        final String host;
        final Map<String, String> headers;

        HeaderRule(String host, Map<String, String> headers) {
            this.host = host;
            this.headers = headers;
        }
    }

    private static final class ProxyRule {
        final List<String> hosts;
        final List<String> urls;
        final String proxy;

        ProxyRule(List<String> hosts, List<String> urls, String proxy) {
            this.hosts = hosts;
            this.urls = urls;
            this.proxy = proxy;
        }
    }

    private static final class DohRule {
        final String name;
        final String url;
        final List<String> ips;

        DohRule(String name, String url, List<String> ips) {
            this.name = name;
            this.url = url;
            this.ips = ips;
        }
    }

    private static final class DohEntry {
        final long at;
        final List<InetAddress> ips;

        DohEntry(long at, List<InetAddress> ips) {
            this.at = at;
            this.ips = ips;
        }
    }

    private static volatile List<HeaderRule> HEADER_RULES = Collections.emptyList();
    private static volatile List<String[]> HOST_RULES = Collections.emptyList();
    private static volatile List<ProxyRule> PROXY_RULES = Collections.emptyList();
    private static volatile List<DohRule> DOH_RULES = Collections.emptyList();
    private static final Map<String, DohEntry> DOH_CACHE = new ConcurrentHashMap<>();

    private static final X509TrustManager TRUST_MANAGER = new X509TrustManager() {
        @Override
        public void checkClientTrusted(X509Certificate[] chain, String authType) {
        }

        @Override
        public void checkServerTrusted(X509Certificate[] chain, String authType) {
        }

        @Override
        public X509Certificate[] getAcceptedIssuers() {
            return new X509Certificate[0];
        }
    };

    private static SSLSocketFactory createSocketFactory() {
        try {
            SSLContext context = SSLContext.getInstance("TLS");
            context.init(null, new TrustManager[] {TRUST_MANAGER}, new SecureRandom());
            return context.getSocketFactory();
        } catch (Exception e) {
            throw new IllegalStateException("trust-all SSLContext unavailable", e);
        }
    }

    private static final SSLSocketFactory SOCKET_FACTORY = createSocketFactory();
    private static final HostnameVerifier HOSTNAME_VERIFIER = (hostname, session) -> true;

    private static final Interceptor HEADER_INTERCEPTOR = new Interceptor() {
        @Override
        public Response intercept(Chain chain) throws IOException {
            Request request = chain.request();
            Map<String, String> matched = headersFor(request.url().host());
            if (matched.isEmpty()) return chain.proceed(request);
            Request.Builder builder = request.newBuilder();
            for (Map.Entry<String, String> entry : matched.entrySet()) {
                if (request.header(entry.getKey()) == null) {
                    builder.header(entry.getKey(), entry.getValue());
                }
            }
            return chain.proceed(builder.build());
        }
    };

    private static final Interceptor DEFLATE_INTERCEPTOR = new Interceptor() {
        @Override
        public Response intercept(Chain chain) throws IOException {
            Response response = chain.proceed(chain.request());
            String encoding = response.header("Content-Encoding");
            if (encoding == null || !encoding.toLowerCase(Locale.ROOT).contains("deflate")) {
                return response;
            }
            ResponseBody body = response.body();
            if (body == null) return response;
            MediaType mediaType = body.contentType();
            byte[] raw = body.bytes();
            byte[] inflated = inflate(raw);
            if (inflated == null) inflated = raw;
            ResponseBody newBody = ResponseBody.create(inflated, mediaType);
            return response.newBuilder()
                    .removeHeader("Content-Encoding")
                    .removeHeader("Content-Length")
                    .body(newBody)
                    .build();
        }
    };

    private static final ProxySelector PROXY_SELECTOR = new ProxySelector() {
        @Override
        public List<Proxy> select(URI uri) {
            if (uri == null) return Collections.singletonList(Proxy.NO_PROXY);
            String host = uri.getHost() == null ? "" : uri.getHost();
            Proxy proxy = proxyFor(host, uri.toString());
            return Collections.singletonList(proxy == null ? Proxy.NO_PROXY : proxy);
        }

        @Override
        public void connectFailed(URI uri, SocketAddress sa, IOException ioe) {
        }
    };

    private static final Dns DNS = new Dns() {
        @Override
        public List<InetAddress> lookup(String hostname) throws UnknownHostException {
            String ip = hostsIp(hostname);
            if (ip != null) {
                List<InetAddress> mapped = parseIps(ip);
                if (!mapped.isEmpty()) return mapped;
            }
            List<InetAddress> doh = dohLookup(hostname);
            if (doh != null && !doh.isEmpty()) return doh;
            return Dns.SYSTEM.lookup(hostname);
        }
    };

    private static final OkHttpClient DOH_CLIENT = applyTrustAll(new OkHttpClient.Builder()
            .connectTimeout(3, TimeUnit.SECONDS)
            .readTimeout(3, TimeUnit.SECONDS)
            .writeTimeout(3, TimeUnit.SECONDS))
            .build();

    /** Trust every certificate and skip hostname checks (TVBox spider clients only). */
    public static OkHttpClient.Builder applyTrustAll(OkHttpClient.Builder builder) {
        return builder
                .sslSocketFactory(SOCKET_FACTORY, TRUST_MANAGER)
                .hostnameVerifier(HOSTNAME_VERIFIER);
    }

    /**
     * Applies the shared TVBox client stack: trust-all TLS, 30s
     * timeouts, config headers, deflate decoding, hosts/DoH DNS and the
     * config proxy selector.
     */
    public static OkHttpClient.Builder configure(OkHttpClient.Builder builder) {
        return applyTrustAll(builder)
                .connectTimeout(30, TimeUnit.SECONDS)
                .readTimeout(30, TimeUnit.SECONDS)
                .writeTimeout(30, TimeUnit.SECONDS)
                .dns(DNS)
                .proxySelector(PROXY_SELECTOR)
                .addInterceptor(HEADER_INTERCEPTOR)
                .addInterceptor(DEFLATE_INTERCEPTOR);
    }

    /** Replaces the cached config network options from the Dart payload JSON. */
    public static void update(String json) {
        if (json == null || json.trim().isEmpty()) {
            HEADER_RULES = Collections.emptyList();
            HOST_RULES = Collections.emptyList();
            PROXY_RULES = Collections.emptyList();
            DOH_RULES = Collections.emptyList();
            DOH_CACHE.clear();
            return;
        }
        try {
            JSONObject root = new JSONObject(json);
            List<HeaderRule> headers = new ArrayList<>();
            JSONArray headerArray = root.optJSONArray("headers");
            if (headerArray != null) {
                for (int i = 0; i < headerArray.length(); i++) {
                    JSONObject item = headerArray.optJSONObject(i);
                    if (item == null) continue;
                    String host = item.optString("host").trim();
                    JSONObject headerObj = item.optJSONObject("header");
                    if (headerObj == null) headerObj = item.optJSONObject("headers");
                    if (host.isEmpty() || headerObj == null) continue;
                    Map<String, String> map = new LinkedHashMap<>();
                    for (java.util.Iterator<String> it = headerObj.keys(); it.hasNext(); ) {
                        String key = it.next();
                        String value = headerObj.optString(key);
                        if (!key.trim().isEmpty() && !value.isEmpty()) map.put(key.trim(), value);
                    }
                    if (!map.isEmpty()) headers.add(new HeaderRule(host, map));
                }
            }
            List<String[]> hosts = new ArrayList<>();
            JSONObject hostsObj = root.optJSONObject("hosts");
            if (hostsObj != null) {
                for (java.util.Iterator<String> it = hostsObj.keys(); it.hasNext(); ) {
                    String key = it.next();
                    String value = hostsObj.optString(key).trim();
                    if (!key.trim().isEmpty() && !value.isEmpty()) {
                        hosts.add(new String[]{key.trim(), value});
                    }
                }
            }
            List<ProxyRule> proxy = new ArrayList<>();
            JSONArray proxyArray = root.optJSONArray("proxy");
            if (proxyArray != null) {
                for (int i = 0; i < proxyArray.length(); i++) {
                    JSONObject item = proxyArray.optJSONObject(i);
                    if (item == null) continue;
                    String url = item.optString("url").trim();
                    if (url.isEmpty()) continue;
                    proxy.add(new ProxyRule(
                            stringList(item.opt("hosts")),
                            stringList(item.opt("urls")),
                            url));
                }
            }
            List<DohRule> doh = new ArrayList<>();
            JSONArray dohArray = root.optJSONArray("doh");
            if (dohArray != null) {
                for (int i = 0; i < dohArray.length(); i++) {
                    JSONObject item = dohArray.optJSONObject(i);
                    if (item == null) continue;
                    String url = item.optString("url").trim();
                    if (url.isEmpty()) continue;
                    doh.add(new DohRule(
                            item.optString("name").trim(),
                            url,
                            stringList(item.opt("ips"))));
                }
            }
            HEADER_RULES = headers;
            HOST_RULES = hosts;
            PROXY_RULES = proxy;
            DOH_RULES = doh;
            DOH_CACHE.clear();
        } catch (Throwable ignored) {
            // Keep the previous snapshot on malformed input.
        }
    }

    private static List<String> stringList(Object value) {
        List<String> out = new ArrayList<>();
        if (value instanceof JSONArray) {
            JSONArray array = (JSONArray) value;
            for (int i = 0; i < array.length(); i++) {
                String item = array.optString(i).trim();
                if (!item.isEmpty()) out.add(item);
            }
        } else if (value instanceof String) {
            for (String part : ((String) value).split("[,\\s]+")) {
                String item = part.trim();
                if (!item.isEmpty()) out.add(item);
            }
        }
        return out;
    }

    /** Root-level headers matched for [host]; later rules override earlier ones. */
    public static Map<String, String> headersFor(String host) {
        List<HeaderRule> rules = HEADER_RULES;
        if (rules.isEmpty() || host == null || host.trim().isEmpty()) return Collections.emptyMap();
        Map<String, String> out = new LinkedHashMap<>();
        for (HeaderRule rule : rules) {
            if (!hostMatches(rule.host, host)) continue;
            for (Map.Entry<String, String> entry : rule.headers.entrySet()) {
                String existing = null;
                for (String key : out.keySet()) {
                    if (key.equalsIgnoreCase(entry.getKey())) {
                        existing = key;
                        break;
                    }
                }
                if (existing != null) out.remove(existing);
                out.put(entry.getKey(), entry.getValue());
            }
        }
        return out;
    }

    /** Exact host, `*` wildcard, `*.domain` wildcard or bare `*`. */
    public static boolean hostMatches(String pattern, String host) {
        String p = pattern == null ? "" : pattern.trim().toLowerCase(Locale.ROOT);
        String h = host == null ? "" : host.trim().toLowerCase(Locale.ROOT);
        if (p.isEmpty() || h.isEmpty()) return false;
        if (p.startsWith(".")) p = "*" + p;
        if (!p.contains("*")) return h.equals(p);
        StringBuilder regex = new StringBuilder("^");
        for (int i = 0; i < p.length(); i++) {
            char ch = p.charAt(i);
            if (ch == '*') {
                regex.append(".*");
            } else {
                regex.append(java.util.regex.Pattern.quote(String.valueOf(ch)));
            }
        }
        regex.append('$');
        try {
            return java.util.regex.Pattern.compile(regex.toString()).matcher(h).matches();
        } catch (Throwable e) {
            return false;
        }
    }

    private static String hostsIp(String host) {
        List<String[]> rules = HOST_RULES;
        if (rules.isEmpty() || host == null) return null;
        for (String[] rule : rules) {
            if (hostMatches(rule[0], host)) return rule[1];
        }
        return null;
    }

    private static List<InetAddress> parseIps(String raw) {
        List<InetAddress> out = new ArrayList<>();
        if (raw == null) return out;
        for (String part : raw.split("[,\\s]+")) {
            String value = part.trim();
            if (value.isEmpty()) continue;
            try {
                out.add(InetAddress.getByName(value));
            } catch (Throwable ignored) {
            }
        }
        return out;
    }

    /** Matching configured proxy for [host]/[url], or null to go direct. */
    public static Proxy proxyFor(String host, String url) {
        String h = host == null ? "" : host.trim().toLowerCase(Locale.ROOT);
        if (h.isEmpty() || h.equals("localhost") || h.equals("127.0.0.1") || h.equals("::1")) return null;
        List<ProxyRule> rules = PROXY_RULES;
        for (ProxyRule rule : rules) {
            boolean matched = rule.hosts.isEmpty() && rule.urls.isEmpty();
            if (!matched) {
                for (String pattern : rule.hosts) {
                    if (hostMatches(pattern, h)) {
                        matched = true;
                        break;
                    }
                }
            }
            if (!matched) {
                for (String pattern : rule.urls) {
                    String p = pattern.trim();
                    if (p.isEmpty()) continue;
                    String lower = p.toLowerCase(Locale.ROOT);
                    if (lower.startsWith("http://") || lower.startsWith("https://")) {
                        if (url != null && url.startsWith(p)) {
                            matched = true;
                            break;
                        }
                        String patternHost = "";
                        try {
                            patternHost = URI.create(p).getHost();
                        } catch (Throwable ignored) {
                        }
                        if (patternHost != null && !patternHost.isEmpty() && hostMatches(patternHost, h)) {
                            matched = true;
                            break;
                        }
                    } else if (hostMatches(p, h)) {
                        matched = true;
                        break;
                    }
                }
            }
            if (matched) {
                Proxy proxy = parseProxy(rule.proxy);
                if (proxy != null) return proxy;
            }
        }
        return null;
    }

    /** Parses `http://host:port` and `socks5://host:port` proxy addresses. */
    public static Proxy parseProxy(String raw) {
        if (raw == null) return null;
        String value = raw.trim();
        if (value.isEmpty()) return null;
        Proxy.Type type = Proxy.Type.HTTP;
        int schemeEnd = value.indexOf("://");
        if (schemeEnd >= 0) {
            String scheme = value.substring(0, schemeEnd).toLowerCase(Locale.ROOT);
            value = value.substring(schemeEnd + 3);
            if (scheme.startsWith("socks")) {
                type = Proxy.Type.SOCKS;
            } else if (!scheme.equals("http") && !scheme.equals("https")) {
                return null;
            }
        }
        int slash = value.indexOf('/');
        if (slash >= 0) value = value.substring(0, slash);
        int at = value.lastIndexOf('@');
        if (at >= 0) value = value.substring(at + 1);
        if (value.isEmpty()) return null;
        String host;
        int port;
        int colon = value.lastIndexOf(':');
        if (colon > 0) {
            host = value.substring(0, colon);
            try {
                port = Integer.parseInt(value.substring(colon + 1));
            } catch (NumberFormatException e) {
                return null;
            }
        } else {
            host = value;
            port = type == Proxy.Type.SOCKS ? 1080 : 80;
        }
        if (host.isEmpty() || port <= 0 || port > 65535) return null;
        return new Proxy(type, InetSocketAddress.createUnresolved(host, port));
    }

    private static List<InetAddress> dohLookup(String host) {
        List<DohRule> rules = DOH_RULES;
        if (rules.isEmpty() || host == null || host.isEmpty()) return null;
        long now = System.currentTimeMillis();
        DohEntry cached = DOH_CACHE.get(host);
        if (cached != null && now - cached.at < 5 * 60_000L && !cached.ips.isEmpty()) return cached.ips;
        for (DohRule rule : rules) {
            if (rule.url.isEmpty()) continue;
            String query = rule.url + (rule.url.contains("?") ? "&" : "?") + "name=" + encode(host) + "&type=A";
            try {
                Request request = new Request.Builder()
                        .url(query)
                        .header("Accept", "application/dns-json")
                        .build();
                List<InetAddress> found = null;
                try (Response response = DOH_CLIENT.newCall(request).execute()) {
                    if (!response.isSuccessful()) continue;
                    ResponseBody body = response.body();
                    if (body == null) continue;
                    String text = body.string();
                    JSONObject json = new JSONObject(text);
                    JSONArray answers = json.optJSONArray("Answer");
                    if (answers == null) continue;
                    List<InetAddress> ips = new ArrayList<>();
                    for (int i = 0; i < answers.length(); i++) {
                        JSONObject item = answers.optJSONObject(i);
                        if (item == null) continue;
                        int type = item.optInt("type", 0);
                        if (type != 1 && type != 28) continue;
                        String data = item.optString("data").trim();
                        if (data.isEmpty()) continue;
                        if (data.startsWith("[") && data.endsWith("]")) {
                            data = data.substring(1, data.length() - 1);
                        }
                        int zone = data.indexOf('%');
                        if (zone > 0) data = data.substring(0, zone);
                        try {
                            ips.add(InetAddress.getByName(data));
                        } catch (Throwable ignored) {
                        }
                    }
                    if (!ips.isEmpty()) found = ips;
                }
                if (found != null) {
                    DOH_CACHE.put(host, new DohEntry(now, found));
                    return found;
                }
            } catch (Throwable ignored) {
                // Try the next DoH endpoint, then fall back to system DNS.
            }
        }
        return null;
    }

    private static String encode(String value) {
        try {
            return URLEncoder.encode(value, "UTF-8");
        } catch (Exception e) {
            return value;
        }
    }

    /** Raw deflate first, then zlib-wrapped; null when neither inflates. */
    static byte[] inflate(byte[] data) {
        if (data == null) return null;
        boolean[] shapes = new boolean[]{true, false};
        for (boolean nowrap : shapes) {
            Inflater inflater = new Inflater(nowrap);
            try {
                inflater.setInput(data);
                ByteArrayOutputStream out = new ByteArrayOutputStream(Math.max(64, data.length * 2));
                byte[] buffer = new byte[8192];
                while (!inflater.finished()) {
                    int count = inflater.inflate(buffer);
                    if (count > 0) {
                        out.write(buffer, 0, count);
                    } else if (inflater.needsInput() || inflater.needsDictionary()) {
                        break;
                    } else {
                        break;
                    }
                }
                if (inflater.finished()) return out.toByteArray();
            } catch (DataFormatException ignored) {
                // Try the other deflate shape.
            } finally {
                inflater.end();
            }
        }
        return null;
    }
}
