package com.github.catvod.utils;

import android.util.Base64;

import com.github.catvod.net.OkHttp;

import java.net.URLDecoder;
import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import java.util.Locale;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

import okhttp3.HttpUrl;
import okhttp3.Request;
import okhttp3.Response;

/**
 * Catvod Decoder surface: FongMi's config/JS response loader plus the
 * common base64/url/hex codec helpers spiders also call.
 */
public class Decoder {

    private static final Pattern JS_URI = Pattern.compile("\"(\\.|\\.\\.)/(.|.+?)\\.js\\?(.|.+?)\"");
    private static final Pattern BASE64_PREFIX = Pattern.compile("[A-Za-z0-9]{8}\\*\\*");

    public static final class Content {
        private final String text;
        private final String url;
        private final String authorization;
        private final boolean successful;

        public Content(String text, String url, String authorization, boolean successful) {
            this.text = text;
            this.url = url;
            this.authorization = authorization;
            this.successful = successful;
        }

        public String text() {
            return text;
        }

        public String url() {
            return url;
        }

        public String authorization() {
            return authorization;
        }

        public boolean successful() {
            return successful;
        }
    }

    public static String getJson(String url, String tag) throws Exception {
        return load(url, tag).text();
    }

    public static Content load(String url, String tag) throws Exception {
        Request request = new Request.Builder().url(url).tag(tag).build();
        try (Response res = OkHttp.client().newCall(request).execute()) {
            HttpUrl httpUrl = res.request().url();
            HttpUrl original = HttpUrl.parse(url);
            int size = original == null ? -1 : original.querySize();
            String resolved = httpUrl.querySize() == size ? httpUrl.toString() : url;
            String body = res.body() == null ? "" : res.body().string();
            String text = verify(resolved, body);
            String authorization = res.isSuccessful() ? res.request().header("Authorization") : null;
            return new Content(text, httpUrl.toString(), authorization, res.isSuccessful());
        }
    }

    private static String verify(String url, String data) throws Exception {
        if (data == null || data.isEmpty()) throw new Exception("Empty response");
        if (Json.isObj(data)) return fix(url, data);
        if (data.contains("**")) data = decodePrefixedBase64(data);
        if (data.startsWith("2423")) data = cbc(data.replaceAll("\\s+", ""));
        return fix(url, data);
    }

    private static String fix(String url, String data) {
        Matcher matcher = JS_URI.matcher(data);
        while (matcher.find()) data = replace(url, data, matcher.group());
        if (data.contains("../")) data = data.replace("../", UriUtil.resolve(url, "../"));
        if (data.contains("./")) data = data.replace("./", UriUtil.resolve(url, "./"));
        if (data.contains("__JS1__")) data = data.replace("__JS1__", "./");
        if (data.contains("__JS2__")) data = data.replace("__JS2__", "../");
        return data;
    }

    private static String replace(String url, String data, String ext) {
        String t = ext.replace("\"./", "\"" + UriUtil.resolve(url, "./"));
        t = t.replace("\"../", "\"" + UriUtil.resolve(url, "../"));
        t = t.replace("./", "__JS1__").replace("../", "__JS2__");
        return data.replace(ext, t);
    }

    private static String cbc(String data) throws Exception {
        String decode = new String(Util.hex2byte(data), StandardCharsets.UTF_8).toLowerCase(Locale.ROOT);
        int keyStart = decode.indexOf("$#");
        int keyEnd = decode.indexOf("#$");
        if (keyStart < 0 || keyEnd < 0) throw new Exception("Invalid CBC payload");
        String key = padEnd(decode.substring(keyStart + 2, keyEnd));
        String iv = padEnd(decode.substring(Math.max(0, decode.length() - 13)));
        int start = data.indexOf("2324");
        if (start < 0 || data.length() <= 26) throw new Exception("Invalid CBC payload");
        String payload = data.substring(start + 4, data.length() - 26);
        byte[] decrypted = Crypto.decryptAesCbc(Util.hex2byte(payload),
                key.getBytes(StandardCharsets.UTF_8), iv.getBytes(StandardCharsets.UTF_8));
        return new String(decrypted, StandardCharsets.UTF_8);
    }

    private static String decodePrefixedBase64(String data) {
        Matcher matcher = BASE64_PREFIX.matcher(data);
        if (!matcher.find() || matcher.end() == data.length()) return data;
        String encoded = data.substring(matcher.end());
        return new String(Base64.decode(encoded, Base64.DEFAULT), StandardCharsets.UTF_8);
    }

    private static String padEnd(String key) {
        return key + "0000000000000000".substring(Math.min(16, key.length()));
    }

    // ------------------------------------------------------- codec helpers

    public static String base64(String src) {
        return Base64.encodeToString((src == null ? "" : src).getBytes(StandardCharsets.UTF_8), Base64.NO_WRAP);
    }

    public static String base64(byte[] bytes) {
        return Base64.encodeToString(bytes == null ? new byte[0] : bytes, Base64.NO_WRAP);
    }

    public static String base64Encode(String src) {
        return base64(src);
    }

    public static String base64Decode(String src) {
        if (src == null) return "";
        try {
            return new String(Base64.decode(src, Base64.DEFAULT), StandardCharsets.UTF_8);
        } catch (Throwable e) {
            return "";
        }
    }

    public static String decodeBase64(String src) {
        return base64Decode(src);
    }

    public static String urlEncode(String src) {
        try {
            return URLEncoder.encode(src == null ? "" : src, "UTF-8");
        } catch (Exception e) {
            return src == null ? "" : src;
        }
    }

    public static String urlDecode(String src) {
        try {
            return URLDecoder.decode(src == null ? "" : src, "UTF-8");
        } catch (Exception e) {
            return src == null ? "" : src;
        }
    }

    public static String url(String src) {
        return urlDecode(src);
    }

    public static byte[] hex2byte(String src) {
        return Util.hex2byte(src);
    }

    public static String hexEncode(byte[] bytes) {
        if (bytes == null) return "";
        StringBuilder out = new StringBuilder(bytes.length * 2);
        for (byte b : bytes) out.append(String.format("%02x", b));
        return out.toString();
    }

    public static String hex(byte[] bytes) {
        return hexEncode(bytes);
    }

    public static String bytes2Hex(byte[] bytes) {
        return hexEncode(bytes);
    }

    public static byte[] hexToBytes(String hex) {
        return Util.hex2byte(hex);
    }
}
