package com.github.catvod;

import com.tudoukey.swipeflow.TvBoxLocalProxyServer;

/**
 * Catvod proxy entry point. Points spiders at the app's built-in loopback
 * TVBox proxy server (127.0.0.1, ephemeral port), which is started on
 * first use. Only loopback is exposed because the server binds 127.0.0.1.
 */
public class Proxy {

    private static volatile int requestedPort = -1;

    public static void set(int port) {
        requestedPort = port;
    }

    public static int getPort() {
        int port = TvBoxLocalProxyServer.ensureStarted();
        return port > 0 ? port : requestedPort;
    }

    public static String getUrl() {
        return getUrl(true);
    }

    public static String getUrl(boolean local) {
        return "http://127.0.0.1:" + getPort() + "/proxy";
    }
}
