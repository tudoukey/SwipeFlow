package com.github.catvod.net;

import com.google.gson.JsonObject;

import okhttp3.Response;
import okhttp3.WebSocket;
import okhttp3.WebSocketListener;
import okio.ByteString;

/** Lightweight WebSocket handle kept for API compatibility. */
public final class NetSocket implements AutoCloseable {

    public interface Listener {
        void accept(NetSocket socket, Event event);
    }

    private volatile WebSocket socket;
    private volatile boolean closed;

    public NetSocket() {
    }

    public boolean send(String text) {
        if (text == null) throw new IllegalArgumentException("WebSocket text is null");
        WebSocket current = socket;
        return !closed && current != null && current.send(text);
    }

    public boolean send(byte[] bytes) {
        if (bytes == null) throw new IllegalArgumentException("WebSocket bytes is null");
        WebSocket current = socket;
        return !closed && current != null && current.send(ByteString.of(bytes));
    }

    public void cancel() {
        closed = true;
        WebSocket current = socket;
        if (current != null) {
            try {
                current.cancel();
            } catch (Throwable ignored) {
            }
        }
    }

    @Override
    public void close() {
        closed = true;
        WebSocket current = socket;
        if (current != null) {
            try {
                current.close(1000, "");
            } catch (Throwable ignored) {
            }
        }
    }

    public static final class Event {
        public final String type;
        public final Object content;
        public final boolean binary;
        public final int code;
        public final String reason;
        public final String error;

        public Event(String type, Object content, int code, String reason, String error) {
            this.type = type;
            this.content = content;
            this.binary = content instanceof byte[];
            this.code = code;
            this.reason = reason;
            this.error = error;
        }

        public Object[] parts() {
            JsonObject metadata = new JsonObject();
            metadata.addProperty("type", type);
            if ("message".equals(type)) metadata.addProperty("binary", binary);
            if ("open".equals(type) || "close".equals(type) || "retry".equals(type)) metadata.addProperty("code", code);
            if (reason != null) metadata.addProperty("reason", reason);
            if (error != null) metadata.addProperty("error", error);
            return new Object[]{metadata.toString(), content};
        }
    }
}
