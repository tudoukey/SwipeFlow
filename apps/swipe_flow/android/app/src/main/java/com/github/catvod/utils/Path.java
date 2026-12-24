package com.github.catvod.utils;

import android.content.Context;
import android.net.Uri;

import com.github.catvod.Runtime;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.InterruptedIOException;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;

/** App-private directories and file helpers spiders may ask for (catvod Path surface). */
public class Path {

    private static final int BUFFER_SIZE = 16 * 1024;
    private static Context appContext;

    public static void init(Context context) {
        appContext = context.getApplicationContext();
    }

    /** Context supplied by the host (used by {@link Runtime#context()}). */
    public static Context appContext() {
        return appContext;
    }

    private static File dir(File parent, String name) {
        File file = name == null || name.isEmpty() ? parent : new File(parent, name);
        if (!file.exists()) file.mkdirs();
        return file;
    }

    public static boolean exists(String path) {
        return path != null && new File(path.replace("file://", "")).exists();
    }

    public static boolean exists(File file) {
        return file != null && file.exists();
    }

    public static File root() {
        return appContext == null ? new File(".") : appContext.getFilesDir();
    }

    public static File cache() {
        return appContext == null ? root() : appContext.getCacheDir();
    }

    public static File files() {
        return root();
    }

    public static String rootPath() {
        return root().getAbsolutePath();
    }

    public static File tv() { return dir(root(), "tv"); }
    public static File backup() { return dir(tv(), "backup"); }
    public static File font() { return dir(tv(), "font"); }
    public static File wall(int index) { return dir(cache(), "wall" + index); }
    public static File wallCache() { return dir(cache(), "wall"); }
    public static File so() { return dir(root(), "so"); }
    public static File js() { return dir(root(), "js"); }
    public static File py() { return dir(root(), "py"); }
    public static File jar() { return dir(root(), "jar"); }
    public static File exoCache() { return dir(cache(), "exo"); }
    public static File mpvCache() { return dir(cache(), "mpv"); }
    public static File mpv() { return dir(root(), "mpv"); }
    public static File epg() { return dir(cache(), "epg"); }
    public static File thunder() { return dir(root(), "thunder"); }
    public static File root(String name) { return dir(root(), name); }
    public static File root(String child, String name) { return new File(dir(root(), child), name); }
    public static File cache(String name) { return new File(cache(), name); }
    public static File files(String name) { return new File(files(), name); }
    public static File mpv(String name) { return new File(mpv(), name); }
    public static File epg(String name) { return new File(epg(), name); }
    public static File js(String name) { return new File(js(), name); }
    public static File py(String name) { return new File(py(), name); }
    public static File jar(String name) { return new File(jar(), name); }
    public static File thunder(String name) { return new File(thunder(), name); }

    /** Resolves a path against app-private storage, falling back to an absolute path. */
    public static File local(String path) {
        if (path == null) return new File(".");
        File file = new File(root(), path.replace("file://", "").replace("file:/", ""));
        return file.exists() ? file : new File(path.replace("file://", ""));
    }

    public static String read(File file) {
        try (FileInputStream in = new FileInputStream(file)) {
            return new String(readToByte(in), StandardCharsets.UTF_8);
        } catch (Exception e) {
            return "";
        }
    }

    public static String read(String path) {
        if (path == null || path.isEmpty()) return "";
        return read(new File(path.replace("file://", "")));
    }

    public static String read(InputStream is) {
        try {
            return readOrThrow(is);
        } catch (IOException e) {
            return "";
        }
    }

    public static String readOrThrow(InputStream is) throws IOException {
        return new String(readToByte(is), StandardCharsets.UTF_8);
    }

    public static InputStream open(Uri uri, String error) throws IOException {
        Context context = Runtime.context();
        if (context == null || uri == null) throw new IOException(error == null ? "Unable to open" : error);
        InputStream input = context.getContentResolver().openInputStream(uri);
        if (input == null) throw new IOException(error == null ? "Unable to open " + uri : error);
        return input;
    }

    public static byte[] readToByte(File file) {
        try (FileInputStream is = new FileInputStream(file)) {
            return readToByte(is);
        } catch (IOException e) {
            return new byte[0];
        }
    }

    public static byte[] readToByte(InputStream is) throws IOException {
        try (InputStream input = is; ByteArrayOutputStream bos = new ByteArrayOutputStream()) {
            transfer(input, bos);
            return bos.toByteArray();
        }
    }

    public static File write(File file, byte[] data) {
        try (FileOutputStream fos = new FileOutputStream(create(file))) {
            fos.write(data);
            fos.flush();
            return file;
        } catch (IOException e) {
            return file;
        }
    }

    public static File write(File file, String text) {
        return write(file, (text == null ? "" : text).getBytes(StandardCharsets.UTF_8));
    }

    public static File write(File file, InputStream is) {
        try (InputStream input = is; FileOutputStream output = new FileOutputStream(create(file))) {
            transfer(input, output);
            return file;
        } catch (IOException e) {
            return file;
        }
    }

    public static void writeAtomically(File file, InputStream is) throws IOException {
        try (InputStream input = is) {
            File parent = file.getAbsoluteFile().getParentFile();
            if (parent == null || (!parent.isDirectory() && !parent.mkdirs() && !parent.isDirectory())) {
                throw new IOException("Unable to create " + parent);
            }
            File temp = File.createTempFile("write-", ".tmp", parent);
            try {
                writeSynced(temp, input);
                move(temp, file);
            } finally {
                clear(temp);
            }
        }
    }

    private static void writeSynced(File file, InputStream input) throws IOException {
        try (FileOutputStream output = new FileOutputStream(file)) {
            transfer(input, output);
            output.flush();
            output.getFD().sync();
        }
    }

    public static void writeAtomically(File file, File source) throws IOException {
        if (source.getCanonicalFile().equals(file.getCanonicalFile())) return;
        writeAtomically(file, new FileInputStream(source));
    }

    public static void writeAtomically(File file, Uri source) throws IOException {
        writeAtomically(file, open(source, "Unable to open " + source));
    }

    public static void writeAtomically(File file, byte[] data) throws IOException {
        writeAtomically(file, new java.io.ByteArrayInputStream(data));
    }

    public static void copy(File in, File out) {
        try {
            copyOrThrow(in, out);
        } catch (IOException ignored) {
        }
    }

    public static void copy(InputStream in, File out) {
        try {
            copyOrThrow(in, out);
        } catch (IOException ignored) {
        }
    }

    private static void copyOrThrow(File in, File out) throws IOException {
        if (!in.getCanonicalFile().equals(out.getCanonicalFile())) {
            copyOrThrow(new FileInputStream(in), out);
        }
    }

    private static void copyOrThrow(InputStream in, File out) throws IOException {
        try (InputStream input = in; FileOutputStream output = new FileOutputStream(create(out))) {
            transfer(input, output);
        }
    }

    private static void transfer(InputStream input, OutputStream output) throws IOException {
        int read;
        byte[] buffer = new byte[BUFFER_SIZE];
        while ((read = input.read(buffer)) != -1) {
            if (Thread.currentThread().isInterrupted()) throw new InterruptedIOException("Canceled");
            output.write(buffer, 0, read);
        }
    }

    public static void deleteIfExists(File file) throws IOException {
        if (file != null && file.exists() && !file.delete() && file.exists()) {
            throw new IOException("Unable to delete " + file);
        }
    }

    public static void move(File source, File target) throws IOException {
        if (source == null || target == null) throw new IOException("Missing file");
        if (target.exists()) target.delete();
        File parent = target.getAbsoluteFile().getParentFile();
        if (parent != null && !parent.exists()) parent.mkdirs();
        if (!source.renameTo(target)) {
            copyOrThrow(source, target);
            deleteIfExists(source);
        }
    }

    public static long size(File file) {
        long total = 0;
        if (file == null) return total;
        if (file.isDirectory()) {
            for (File child : list(file)) total += size(child);
        } else {
            total = file.length();
        }
        return total;
    }

    public static long available(File file) {
        File directory = file == null ? null : file.getAbsoluteFile();
        while (directory != null && !directory.isDirectory()) directory = directory.getParentFile();
        return directory == null ? 0 : directory.getUsableSpace();
    }

    public static void requireSpace(File file, long bytes) throws IOException {
        if (bytes > 0 && available(file) < bytes) throw new IOException("Insufficient storage space");
    }

    public static void sort(File[] files) {
        if (files == null) return;
        Arrays.sort(files, (o1, o2) -> {
            if (o1.isDirectory() && o2.isFile()) return -1;
            if (o1.isFile() && o2.isDirectory()) return 1;
            return o1.getName().compareToIgnoreCase(o2.getName());
        });
    }

    public static List<File> list(File dir) {
        if (dir == null) return new ArrayList<>();
        File[] files = dir.listFiles();
        if (files != null) sort(files);
        return files == null ? new ArrayList<>() : new ArrayList<>(Arrays.asList(files));
    }

    public static void clear(File dir) {
        if (dir == null || !dir.exists()) return;
        if (dir.isDirectory()) {
            for (File file : list(dir)) clear(file);
        }
        dir.delete();
    }

    public static File create(File file) {
        try {
            File parent = file.getParentFile();
            if (parent != null) mkdir(parent);
            if (file.exists()) {
                if (!file.delete() && file.exists()) {
                    // Strip read-only flag inherited from cached files.
                    file.setWritable(true);
                    file.delete();
                }
            }
            file.createNewFile();
            return file;
        } catch (IOException e) {
            return file;
        }
    }

    public static File mkdir(File file) {
        if (file == null) return null;
        if (!file.exists()) file.mkdirs();
        return file;
    }

    public static File mkdir(String path) {
        if (path == null) return null;
        return mkdir(new File(path));
    }

    public static File chmod(File file) {
        if (file == null) return null;
        file.setReadable(true, false);
        file.setWritable(true, false);
        file.setExecutable(true, false);
        return file;
    }
}
