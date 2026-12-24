package com.github.catvod.utils;

import android.content.Context;

import com.github.catvod.Runtime;

import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.nio.charset.StandardCharsets;

/**
 * Per-site key/value store for catvod spiders, persisted as JSON files under
 * {@code filesDir/tvbox_local/}. Instances constructed with a site key are
 * isolated from each other; the no-arg form keeps working for Spider's
 * default field initializer (a shared "default" bucket).
 */
public class Local {

    private static final Object LOCK = new Object();
    private static final String DIR_NAME = "tvbox_local";

    private final String siteKey;
    private final String fileName;

    public Local() {
        this("default");
    }

    public Local(String siteKey) {
        String key = siteKey == null || siteKey.isEmpty() ? "default" : siteKey;
        this.siteKey = key;
        this.fileName = Crypto.sha256(key) + ".json";
    }

    /** Original file handle helper spiders may reference. */
    public File file(String name) {
        return Path.files(name);
    }

    public String getSiteKey() {
        return siteKey;
    }

    public String get(String key) {
        if (key == null || key.isEmpty()) return null;
        synchronized (LOCK) {
            JSONObject data = load();
            if (!data.has(key) || data.isNull(key)) return null;
            Object value = data.opt(key);
            return value == null || value == JSONObject.NULL ? null : value.toString();
        }
    }

    public String get(String key, String defaultValue) {
        String value = get(key);
        return value == null ? defaultValue : value;
    }

    public void set(String key, String value) {
        if (key == null || key.isEmpty()) return;
        synchronized (LOCK) {
            if (value == null) {
                JSONObject data = load();
                data.remove(key);
                save(data);
                return;
            }
            JSONObject data = load();
            try {
                data.put(key, value);
            } catch (Exception ignored) {
                return;
            }
            save(data);
        }
    }

    public void delete(String key) {
        if (key == null || key.isEmpty()) return;
        synchronized (LOCK) {
            JSONObject data = load();
            if (data.has(key)) {
                data.remove(key);
                save(data);
            }
        }
    }

    public void clear() {
        synchronized (LOCK) {
            save(new JSONObject());
        }
    }

    private static File dir() {
        Context context = Runtime.context();
        File base = context == null ? Path.files() : context.getFilesDir();
        File dir = new File(base, DIR_NAME);
        if (!dir.exists()) dir.mkdirs();
        return dir;
    }

    private File storeFile() {
        return new File(dir(), fileName);
    }

    private JSONObject load() {
        File file = storeFile();
        if (!file.isFile() || file.length() == 0) return new JSONObject();
        try (FileInputStream in = new FileInputStream(file)) {
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            byte[] buffer = new byte[8192];
            int count;
            while ((count = in.read(buffer)) != -1) out.write(buffer, 0, count);
            String text = new String(out.toByteArray(), StandardCharsets.UTF_8);
            return new JSONObject(text);
        } catch (Exception e) {
            return new JSONObject();
        }
    }

    private void save(JSONObject data) {
        File target = storeFile();
        File parent = target.getParentFile();
        if (parent != null && !parent.exists()) parent.mkdirs();
        File temp = new File(parent, target.getName() + ".tmp");
        try (FileOutputStream out = new FileOutputStream(temp)) {
            out.write(data.toString().getBytes(StandardCharsets.UTF_8));
            out.flush();
            out.getFD().sync();
        } catch (Exception e) {
            return;
        }
        if (target.exists()) target.delete();
        if (!temp.renameTo(target)) {
            try (FileOutputStream out = new FileOutputStream(target)) {
                out.write(data.toString().getBytes(StandardCharsets.UTF_8));
            } catch (Exception ignored) {
            }
            temp.delete();
        }
    }
}
