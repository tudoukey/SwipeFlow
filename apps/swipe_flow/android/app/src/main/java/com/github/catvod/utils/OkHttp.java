package com.github.catvod.utils;

import java.net.InetSocketAddress;
import java.net.Proxy;
import java.util.Map;

import okhttp3.FormBody;
import okhttp3.Headers;
import okhttp3.MediaType;
import okhttp3.OkHttpClient;
import okhttp3.Request;
import okhttp3.RequestBody;
import okhttp3.Response;

/**
 * HTTP helpers spiders call (catvod's OkHttp utility surface,
 * reimplemented on the real okhttp the app ships).
 */
public class OkHttp {

    private static final OkHttpClient CLIENT = com.github.catvod.net.TvBoxNetConfig.configure(new OkHttpClient.Builder()).build();

    public static OkHttpClient client() {
        return CLIENT;
    }

    public static String string(String url) {
        return string(url, null);
    }

    public static String string(String url, Map<String, String> headers) {
        try {
            Request.Builder builder = new Request.Builder().url(url);
            if (headers != null) builder.headers(Headers.of(headers));
            try (Response response = CLIENT.newCall(builder.build()).execute()) {
                return response.body() == null ? "" : response.body().string();
            }
        } catch (Exception e) {
            return "";
        }
    }

    /** FongMi form: fetch [url] through a proxy (host:port or scheme://host:port); unparseable proxy = direct. Never throws: spiders expect "" on any failure, including malformed URLs built from bare ids. */
    public static String string(String proxy, String url, Map<String, String> headers) {
        try {
            Request.Builder builder = new Request.Builder().url(url);
            if (headers != null) builder.headers(Headers.of(headers));
            try (Response response = proxied(proxy).newCall(builder.build()).execute()) {
                return response.body() == null ? "" : response.body().string();
            }
        } catch (Exception e) {
            return "";
        }
    }

    public static OkHttpClient proxied(String proxy) {
        Proxy parsed = parseProxy(proxy);
        return parsed == null ? CLIENT : CLIENT.newBuilder().proxy(parsed).build();
    }

    static Proxy parseProxy(String proxy) {
        if (proxy == null) return null;
        String value = proxy.trim();
        if (value.isEmpty()) return null;
        Proxy.Type type = Proxy.Type.HTTP;
        if (value.startsWith("socks5://") || value.startsWith("socks://")) {
            type = Proxy.Type.SOCKS;
            value = value.substring(value.indexOf("://") + 3);
        } else if (value.contains("://")) {
            value = value.substring(value.indexOf("://") + 3);
        }
        int slash = value.indexOf('/');
        if (slash >= 0) value = value.substring(0, slash);
        int at = value.lastIndexOf('@');
        if (at >= 0) value = value.substring(at + 1);
        int colon = value.lastIndexOf(':');
        if (colon <= 0) return null;
        try {
            int port = Integer.parseInt(value.substring(colon + 1));
            if (port <= 0 || port > 65535) return null;
            return new Proxy(type, new InetSocketAddress(value.substring(0, colon), port));
        } catch (Exception e) {
            return null;
        }
    }

    public static String post(String url, Map<String, String> params) {
        return post(url, params, null);
    }

    public static String post(String url, Map<String, String> params, Map<String, String> headers) {
        try {
            FormBody.Builder form = new FormBody.Builder();
            if (params != null) {
                for (Map.Entry<String, String> entry : params.entrySet()) {
                    form.add(entry.getKey(), entry.getValue() == null ? "" : entry.getValue());
                }
            }
            Request.Builder builder = new Request.Builder().url(url).post(form.build());
            if (headers != null) builder.headers(Headers.of(headers));
            try (Response response = CLIENT.newCall(builder.build()).execute()) {
                return response.body() == null ? "" : response.body().string();
            }
        } catch (Exception e) {
            return "";
        }
    }

    public static String post(String url, String json) {
        try {
            RequestBody body = RequestBody.create(json, MediaType.get("application/json; charset=utf-8"));
            Request request = new Request.Builder().url(url).post(body).build();
            try (Response response = CLIENT.newCall(request).execute()) {
                return response.body() == null ? "" : response.body().string();
            }
        } catch (Exception e) {
            return "";
        }
    }
}
