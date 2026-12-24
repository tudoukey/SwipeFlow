package com.github.catvod.net;

import com.google.gson.JsonElement;
import com.google.gson.JsonObject;

import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import java.util.Locale;
import java.util.Map;

import okhttp3.HttpUrl;
import okhttp3.MediaType;
import okhttp3.Request;
import okhttp3.RequestBody;

/** Builds an OkHttp request from a URL and {@link NetOptions}. */
public final class NetRequest {

    private NetRequest() {
    }

    public static Request build(String url, NetOptions options, boolean socket) {
        if (url == null || url.trim().isEmpty()) throw new IllegalArgumentException("URL is required");
        NetOptions opt = options == null ? new NetOptions() : options;
        String method = opt.getMethod().toUpperCase(Locale.ROOT);
        Map<String, String> headers = opt.getHeader();
        String target = url.trim();
        String bodyText = opt.getBody();

        JsonElement params = opt.getParams();
        if (params != null && params.isJsonObject()) {
            if ("GET".equals(method) || "HEAD".equals(method)) {
                target = appendQuery(target, params.getAsJsonObject());
            } else if (bodyText == null) {
                bodyText = formEncode(params.getAsJsonObject());
            }
        }
        JsonElement data = opt.getData();
        if (bodyText == null && data != null && !data.isJsonNull()) {
            bodyText = data.isJsonPrimitive() ? data.getAsString() : data.toString();
        }

        Request.Builder builder = new Request.Builder().url(target);
        for (Map.Entry<String, String> entry : headers.entrySet()) {
            String name = entry.getKey();
            String value = entry.getValue();
            if (name == null || name.trim().isEmpty() || value == null) continue;
            try {
                builder.header(name.trim(), value);
            } catch (Throwable ignored) {
            }
        }
        if ("GET".equals(method) || "HEAD".equals(method)) {
            builder.method(method, null);
        } else {
            String contentType = headerValue(headers, "Content-Type");
            if (contentType == null || contentType.trim().isEmpty()) {
                boolean form = "form".equalsIgnoreCase(opt.getPostType())
                        || (data == null && params != null && params.isJsonObject());
                contentType = form ? "application/x-www-form-urlencoded; charset=utf-8"
                        : "application/json; charset=utf-8";
            }
            MediaType mediaType = MediaType.parse(contentType);
            RequestBody body = RequestBody.create(bodyText == null ? "" : bodyText, mediaType);
            builder.method(method, body);
        }
        return builder.build();
    }

    private static String headerValue(Map<String, String> headers, String name) {
        for (Map.Entry<String, String> entry : headers.entrySet()) {
            if (entry.getKey() != null && entry.getKey().equalsIgnoreCase(name)) return entry.getValue();
        }
        return null;
    }

    private static String appendQuery(String url, JsonObject params) {
        HttpUrl parsed = HttpUrl.parse(url);
        if (parsed == null) {
            StringBuilder out = new StringBuilder(url);
            char sep = url.contains("?") ? '&' : '?';
            for (Map.Entry<String, JsonElement> entry : params.entrySet()) {
                out.append(sep).append(encode(entry.getKey())).append('=').append(encode(valueText(entry.getValue())));
                sep = '&';
            }
            return out.toString();
        }
        HttpUrl.Builder builder = parsed.newBuilder();
        for (Map.Entry<String, JsonElement> entry : params.entrySet()) {
            builder.addQueryParameter(entry.getKey(), valueText(entry.getValue()));
        }
        return builder.build().toString();
    }

    private static String formEncode(JsonObject params) {
        StringBuilder out = new StringBuilder();
        for (Map.Entry<String, JsonElement> entry : params.entrySet()) {
            if (out.length() > 0) out.append('&');
            out.append(encode(entry.getKey())).append('=').append(encode(valueText(entry.getValue())));
        }
        return out.toString();
    }

    private static String valueText(JsonElement value) {
        if (value == null || value.isJsonNull()) return "";
        if (value.isJsonPrimitive()) return value.getAsString();
        return value.toString();
    }

    private static String encode(String value) {
        try {
            return URLEncoder.encode(value == null ? "" : value, StandardCharsets.UTF_8.name());
        } catch (Exception e) {
            return value == null ? "" : value;
        }
    }
}
