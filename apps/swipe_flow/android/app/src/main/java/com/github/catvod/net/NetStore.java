package com.github.catvod.net;

import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;

/** Small in-memory store backing NetCache. */
public class NetStore {

    private final String siteKey;
    private final Map<String, String> values = new ConcurrentHashMap<>();

    public NetStore() {
        this("");
    }

    public NetStore(String siteKey) {
        this.siteKey = siteKey == null ? "" : siteKey;
    }

    public String getSiteKey() {
        return siteKey;
    }

    public String get(String key) {
        return values.get(key);
    }

    public void put(String key, String value) {
        if (key != null && value != null) values.put(key, value);
    }

    public void set(String key, String value) {
        put(key, value);
    }

    public void remove(String key) {
        if (key != null) values.remove(key);
    }

    public void clear() {
        values.clear();
    }
}
