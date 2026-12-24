package com.github.catvod.net;

/** Minimal cache holder for API compatibility. */
public final class NetCache implements AutoCloseable {

    private final NetStore store;

    public NetCache() {
        this(null);
    }

    public NetCache(NetStore store) {
        this.store = store;
    }

    public String peek(String key) {
        return store == null ? null : store.get(key);
    }

    public void clear() {
        if (store != null) store.clear();
    }

    public void clear(String key) {
        if (store != null) store.remove(key);
    }

    @Override
    public void close() {
    }
}
