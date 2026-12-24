package com.github.catvod.net;

import android.os.CancellationSignal;

import java.io.BufferedInputStream;
import java.io.ByteArrayInputStream;
import java.io.Closeable;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.InterruptedIOException;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.function.BiConsumer;

import okhttp3.Call;
import okhttp3.OkHttpClient;
import okhttp3.Request;
import okhttp3.Response;
import okhttp3.ResponseBody;

/** Simple catvod Download builder on top of the app's OkHttp client. */
public final class Download implements AutoCloseable {

    public interface ProgressListener {
        void onProgress(long total, long bytes, float percent);
    }

    public interface Callback {
        default void progress(long total, long downloaded, long speed) {
        }

        default void paused() {
        }

        default void progress(int progress) {
        }

        void error(String msg);

        void success(File file);
    }

    private static final ExecutorService WORKERS = Executors.newCachedThreadPool(runnable -> {
        Thread thread = new Thread(runnable, "tvbox-download");
        thread.setDaemon(true);
        return thread;
    });

    private final File target;
    private Request request;
    private Call.Factory factory;
    private Callback callback;
    private Future<?> future;
    private volatile Call call;
    private volatile boolean canceled;
    private volatile boolean paused;
    private volatile long speed;
    private long maxBytes = Long.MAX_VALUE;
    private long expectedSize = -1;
    private int threads;
    private boolean resume = true;
    private boolean allowEmpty;
    private boolean strictStatus = true;
    private File directory;
    private File previousDirectory;
    private String tag;

    public static Download create(String url, File target) {
        return new Download(url, target);
    }

    public Download(String url, File target) {
        this(new Request.Builder().url(url).build(), target);
    }

    public Download(Request request, File target) {
        this.request = request;
        this.target = target;
    }

    public Download tag(String tag) {
        this.tag = tag;
        return this;
    }

    public Download directory(File directory) {
        this.directory = directory;
        return this;
    }

    public Download previousDirectory(File directory) {
        this.previousDirectory = directory;
        return this;
    }

    public static synchronized Closeable retain(File... files) throws IOException {
        return () -> {
        };
    }

    public static synchronized void clearCache(File file) throws IOException {
        if (file != null && file.exists()) {
            if (file.isDirectory()) {
                File[] children = file.listFiles();
                if (children != null) for (File child : children) clearCache(child);
            }
            file.delete();
        }
    }

    public Download maxBytes(long maxBytes) {
        this.maxBytes = maxBytes > 0 ? maxBytes : Long.MAX_VALUE;
        return this;
    }

    public Download size(long size) {
        this.expectedSize = size;
        return this;
    }

    public Download threads(int threads) {
        this.threads = Math.max(0, Math.min(4, threads));
        return this;
    }

    public Download resume(boolean resume) {
        this.resume = resume;
        return this;
    }

    public Download allowEmpty(boolean allowEmpty) {
        this.allowEmpty = allowEmpty;
        return this;
    }

    public Download strictStatus(boolean strictStatus) {
        this.strictStatus = strictStatus;
        return this;
    }

    public File get() throws IOException {
        return get(null, null);
    }

    public File get(CancellationSignal cancellation, final ProgressListener progress) throws IOException {
        File parent = target.getAbsoluteFile().getParentFile();
        if (parent != null && !parent.exists()) parent.mkdirs();
        Request req = request;
        if (tag != null) req = req.newBuilder().tag(tag).build();
        Call.Factory owner = factory != null ? factory : OkHttp.client();
        Call current = owner.newCall(req);
        call = current;
        if (cancellation != null) {
            try {
                cancellation.setOnCancelListener(() -> {
                    canceled = true;
                    current.cancel();
                });
            } catch (Throwable ignored) {
            }
        }
        try (Response response = current.execute()) {
            if (strictStatus && (response.code() < 200 || response.code() >= 300)) {
                throw new IOException("HTTP " + response.code());
            }
            ResponseBody body = response.body();
            long total = body == null ? 0 : body.contentLength();
            long downloaded = 0;
            long started = System.nanoTime();
            try (InputStream in = body == null ? new ByteArrayInputStream(new byte[0]) : body.byteStream();
                 FileOutputStream out = new FileOutputStream(target)) {
                byte[] buffer = new byte[64 * 1024];
                int count;
                while ((count = in.read(buffer)) != -1) {
                    if (canceled) throw new InterruptedIOException("Canceled");
                    while (paused) {
                        try {
                            Thread.sleep(100);
                        } catch (InterruptedException e) {
                            Thread.currentThread().interrupt();
                            throw new InterruptedIOException("Paused");
                        }
                    }
                    downloaded += count;
                    if (downloaded > maxBytes) throw new IOException("File is too large");
                    out.write(buffer, 0, count);
                    long elapsed = Math.max(1, System.nanoTime() - started);
                    speed = downloaded * 1_000_000_000L / elapsed;
                    float percent = total > 0 ? downloaded * 100f / total : 0f;
                    if (progress != null) progress.onProgress(total, downloaded, percent);
                    if (callback != null) {
                        callback.progress(total, downloaded, speed);
                        callback.progress((int) percent);
                    }
                }
            }
            if (!allowEmpty && target.length() == 0) throw new IOException("Empty response");
            if (expectedSize >= 0 && target.length() != expectedSize) throw new IOException("Size mismatch");
            return target;
        } catch (IOException e) {
            if (paused) {
                if (callback != null) callback.paused();
                return target;
            }
            throw e;
        } finally {
            if (call == current) call = null;
        }
    }

    public void start(Callback callback) {
        start(null, callback);
    }

    public void start(Call.Factory factory, Callback callback) {
        this.factory = factory;
        this.callback = callback;
        this.paused = false;
        this.canceled = false;
        final Callback target = callback;
        future = WORKERS.submit(() -> {
            try {
                File file = get();
                if (!paused && target != null) target.success(file);
            } catch (Throwable error) {
                if (!paused && target != null) {
                    target.error(error.getMessage() == null ? error.toString() : error.getMessage());
                }
            }
        });
    }

    public Download cancel() {
        canceled = true;
        Call current = call;
        if (current != null) current.cancel();
        if (future != null) future.cancel(true);
        return this;
    }

    public Download pause() {
        paused = true;
        Call current = call;
        if (current != null) current.cancel();
        return this;
    }

    public long getSpeed() {
        return speed;
    }

    public Request request() throws IOException {
        return request(null);
    }

    public Request request(Call.Factory factory) throws IOException {
        Request req = request;
        if (tag != null) req = req.newBuilder().tag(tag).build();
        return req;
    }

    public static void clearExpired(File directory) throws IOException {
        if (directory == null || !directory.isDirectory()) return;
        long cutoff = System.currentTimeMillis() - 7L * 24 * 60 * 60 * 1000;
        File[] files = directory.listFiles();
        if (files == null) return;
        for (File file : files) {
            if (file.lastModified() < cutoff) clearCache(file);
        }
    }

    public void write(Call call, Response response, BiConsumer<Long, Long> progress) throws IOException {
        ResponseBody body = response.body();
        if (body == null) return;
        File parent = target.getAbsoluteFile().getParentFile();
        if (parent != null && !parent.exists()) parent.mkdirs();
        long total = body.contentLength();
        long downloaded = 0;
        try (InputStream in = new BufferedInputStream(body.byteStream());
             FileOutputStream out = new FileOutputStream(target)) {
            byte[] buffer = new byte[64 * 1024];
            int count;
            while ((count = in.read(buffer)) != -1) {
                downloaded += count;
                out.write(buffer, 0, count);
                if (progress != null) progress.accept(total, downloaded);
            }
        }
    }

    @Override
    public void close() throws IOException {
        cancel();
    }
}
