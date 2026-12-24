package com.github.catvod.crawler;

import android.app.Activity;
import android.content.Context;
import android.net.Uri;

import com.github.catvod.Proxy;
import com.github.catvod.Runtime;
import com.github.catvod.net.Net;
import com.github.catvod.utils.Dialog;
import com.github.catvod.utils.Js;
import com.github.catvod.utils.Local;

import org.json.JSONObject;

import java.util.Collections;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.function.Consumer;

import okhttp3.Dns;

/**
 * catvod Spider API surface TVBox type-3 JAR spiders link against
 * (TVBoxOSC/FongMi host approach, reimplemented; only the public
 * signatures spiders are compiled against are kept). Spiders return
 * the same JSON shape CMS/T4 sites return.
 */
public abstract class Spider implements AutoCloseable {

    public static final JSONObject empty = new JSONObject();

    public String siteKey;
    public Net net = new Net();
    public Local local = new Local();
    public final Js js = new Js();

    public JSONObject dialog(JSONObject options) throws Exception {
        return new JSONObject();
    }

    public JSONObject dialog(JSONObject options, Dialog.Callback callback) throws Exception {
        return new JSONObject();
    }

    public final void closeDialog() {
    }

    public static Dns safeDns() {
        return Dns.SYSTEM;
    }

    public Activity getActivity() {
        return Runtime.activity();
    }

    public String proxyUrl() {
        return proxyUrl(Collections.<String, String>emptyMap());
    }

    public String proxyUrl(Map<String, String> params) {
        return proxyUrl(params, true);
    }

    /**
     * Real URL of the built-in local /proxy server for this JAR site,
     * routed with do=jar and siteKey so the host knows which spider to call.
     */
    public String proxyUrl(Map<String, String> params, boolean local) {
        Map<String, String> values = params == null ? Collections.<String, String>emptyMap() : params;
        Uri.Builder url = Uri.parse(Proxy.getUrl(local)).buildUpon();
        url.appendQueryParameter("do", "jar");
        url.appendQueryParameter("siteKey", siteKey == null ? "" : siteKey);
        for (Map.Entry<String, String> entry : values.entrySet()) {
            Object key = entry.getKey();
            Object value = entry.getValue();
            if (!(key instanceof String) || !(value instanceof String)) {
                throw new IllegalArgumentException("Proxy parameters require string keys and values");
            }
            String name = (String) key;
            if ("do".equals(name) || "siteKey".equals(name)) {
                throw new IllegalArgumentException("Reserved proxy parameter");
            }
            url.appendQueryParameter(name, (String) value);
        }
        return url.build().toString();
    }

    public String danmakuUrl(String id) {
        return "";
    }

    public static String danmakuUrl(String siteKey, String id) {
        return "";
    }

    public void init(Context context) throws Exception {
    }

    public void init(Context context, String extend) throws Exception {
        init(context);
    }

    public String homeContent(boolean filter) throws Exception {
        return "{\"class\":[]}";
    }

    public String homeVideoContent() throws Exception {
        return "{\"list\":[]}";
    }

    public String categoryContent(String tid, String pg, boolean filter, HashMap<String, String> extend)
            throws Exception {
        return "{\"list\":[]}";
    }

    public String detailContent(List<String> ids) throws Exception {
        return "{\"list\":[]}";
    }

    public String searchContent(String key, boolean quick) throws Exception {
        return "{\"list\":[]}";
    }

    public String searchContent(String key, boolean quick, String pg) throws Exception {
        return searchContent(key, quick);
    }

    public String playerContent(String flag, String id, List<String> vipFlags) throws Exception {
        return "{}";
    }

    public String liveContent(String url) throws Exception {
        return "";
    }

    public boolean manualVideoCheck() throws Exception {
        return false;
    }

    public boolean isVideoFormat(String url) throws Exception {
        return false;
    }

    public Object[] proxy(Map<String, String> params) throws Exception {
        return null;
    }

    public String action(String action) throws Exception {
        return "{}";
    }

    public AutoCloseable danmaku(String id, Consumer<JSONObject> emit) throws Exception {
        return () -> { };
    }

    public void destroy() {
    }

    @Override
    public void close() {
        destroy();
    }
}
