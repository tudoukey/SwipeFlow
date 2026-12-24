package com.github.catvod.net;

import java.util.LinkedHashMap;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;

/** Lightweight request trace facade kept for API compatibility. */
public final class NetTrace implements AutoCloseable {

    private static final Map<String, NetTrace> TRACES = new ConcurrentHashMap<>();

    private final String key;
    private volatile boolean running;

    public NetTrace(String key) {
        this.key = key == null ? "" : key;
    }

    public static NetTrace find(String key) {
        if (key == null || key.isEmpty()) return null;
        return TRACES.get(key);
    }

    public synchronized void start() {
        running = true;
        TRACES.put(key, this);
    }

    public synchronized void stop() {
        running = false;
    }

    public synchronized Map<String, Object> snapshot() {
        Map<String, Object> out = new LinkedHashMap<>();
        out.put("key", key);
        out.put("running", running);
        return out;
    }

    @Override
    public void close() {
        stop();
        TRACES.remove(key, this);
    }
}
