package com.github.catvod.net;

import java.util.Map;
import java.util.concurrent.TimeUnit;

import okhttp3.Call;
import okhttp3.Headers;
import okhttp3.OkHttpClient;
import okhttp3.Request;
import okhttp3.RequestBody;
import okhttp3.Response;

/** HTTP helpers spiders call (catvod net OkHttp surface). */
public class OkHttp {

    private static final OkHttpClient CLIENT = TvBoxNetConfig.configure(new OkHttpClient.Builder()).build();

    public static OkHttpClient client() {
        return CLIENT;
    }

    public static OkHttpClient player() {
        return CLIENT;
    }

    public static OkHttpClient client(long timeout) {
        return CLIENT.newBuilder()
                .connectTimeout(timeout, TimeUnit.MILLISECONDS)
                .readTimeout(timeout, TimeUnit.MILLISECONDS)
                .writeTimeout(timeout, TimeUnit.MILLISECONDS)
                .build();
    }

    public static OkHttpClient client(boolean redirect, long timeout) {
        return client(timeout).newBuilder().followRedirects(redirect).build();
    }

    public static OkHttpClient noRedirect() {
        return CLIENT.newBuilder().followRedirects(false).followSslRedirects(false).build();
    }

    public static OkHttpClient noRedirect(long timeout) {
        return client(timeout).newBuilder().followRedirects(false).followSslRedirects(false).build();
    }

    public static OkHttpClient.Builder noRedirectBuilder() {
        return noRedirect().newBuilder();
    }

    public static OkHttpClient.Builder isolatedBuilder() {
        return CLIENT.newBuilder();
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

    /** FongMi form: fetch [url] through a proxy; never throws, "" on failure (incl. malformed URLs from bare ids). */
    public static String string(String proxy, String url, Map<String, String> headers) {
        try {
            Request.Builder builder = new Request.Builder().url(url);
            if (headers != null) builder.headers(Headers.of(headers));
            try (Response response = com.github.catvod.utils.OkHttp.proxied(proxy)
                    .newCall(builder.build()).execute()) {
                return response.body() == null ? "" : response.body().string();
            }
        } catch (Exception e) {
            return "";
        }
    }

    public static String post(String proxy, String url, Map<String, String> params, Map<String, String> headers) {
        return com.github.catvod.utils.OkHttp.post(url, params, headers);
    }

    public static Call newCall(String url) {
        return CLIENT.newCall(new Request.Builder().url(url).build());
    }

    public static Call newCall(String url, String tag) {
        return CLIENT.newCall(new Request.Builder().url(url).tag(tag).build());
    }

    public static Call newCall(OkHttpClient client, String url) {
        return client.newCall(new Request.Builder().url(url).build());
    }

    public static Call newCall(OkHttpClient client, String url, String tag) {
        return client.newCall(new Request.Builder().url(url).tag(tag).build());
    }

    public static Call newCall(String url, Map<String, String> headers) {
        Request.Builder builder = new Request.Builder().url(url);
        if (headers != null) builder.headers(Headers.of(headers));
        return CLIENT.newCall(builder.build());
    }

    public static Call newCall(String url, RequestBody body, String tag) {
        return CLIENT.newCall(new Request.Builder().url(url).post(body).tag(tag).build());
    }

    public static Call newCall(OkHttpClient client, String url, RequestBody body) {
        return client.newCall(new Request.Builder().url(url).post(body).build());
    }

    public static void cancel(String tag) {
        for (Call call : CLIENT.dispatcher().runningCalls()) {
            if (tag != null && tag.equals(call.request().tag())) call.cancel();
        }
        for (Call call : CLIENT.dispatcher().queuedCalls()) {
            if (tag != null && tag.equals(call.request().tag())) call.cancel();
        }
    }
}
