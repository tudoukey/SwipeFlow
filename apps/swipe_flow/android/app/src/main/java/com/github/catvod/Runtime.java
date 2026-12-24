package com.github.catvod;

import android.app.Activity;
import android.content.Context;

import com.github.catvod.utils.Path;

import java.lang.ref.WeakReference;

/** Process-wide Android context holder for catvod spiders. */
public class Runtime {

    private static volatile WeakReference<Context> appContext;
    private static volatile WeakReference<Activity> currentActivity;

    public static void init(Context context) {
        if (context == null) return;
        Context application = context.getApplicationContext();
        appContext = new WeakReference<>(application != null ? application : context);
        if (context instanceof Activity) currentActivity = new WeakReference<>((Activity) context);
    }

    public static void set(Context context) {
        init(context);
    }

    public static Context context() {
        WeakReference<Context> reference = appContext;
        Context value = reference == null ? null : reference.get();
        if (value != null) return value;
        return Path.appContext();
    }

    public static Context getContext() {
        return context();
    }

    public static void setActivity(Activity activity) {
        currentActivity = activity == null ? null : new WeakReference<>(activity);
    }

    public static Activity activity() {
        WeakReference<Activity> reference = currentActivity;
        Activity value = reference == null ? null : reference.get();
        if (value == null || value.isFinishing() || value.isDestroyed()) return null;
        return value;
    }

    public static Activity getActivity() {
        return activity();
    }
}
