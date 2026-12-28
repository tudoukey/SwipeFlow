package com.tudoukey.swipeflow

import android.annotation.TargetApi
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry

/**
 * Foreground lifetime and notification-bar side of an in-app update
 * download. The download itself stays in Dart (FileDownloader, resumable
 * .part file, global session); this service only keeps the process alive
 * while the app is in the background and shows the progress notification,
 * so switching away no longer kills the connection and forces a restart.
 *
 * - `start` puts the service in the foreground with the progress
 *   notification; `progress` updates that same notification in place
 *   through NotificationManager.notify (never startForegroundService again,
 *   which some vendors throttle or flash).
 * - `complete` removes the ongoing notification and leaves a separate,
 *   clearable "download complete, tap to install" notification whose tap
 *   opens the app with the completed file's path.
 * - `stop` removes the progress notification and stops the service;
 *   `clear` removes only the completed notification.
 * - A tap on either notification opens MainActivity with [ACTION_OPEN] and
 *   the kind of notification ("progress" / "complete"); [UpdateDownloadPlugin]
 *   forwards it to Dart, which reopens the shared download dialog (or
 *   opens the installer after the process was restarted).
 */
class UpdateDownloadService : Service() {
    private var currentTitle: String = "正在下载更新"
    private var currentPercent: Int = -1
    private var currentDetail: String? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        instance = this
    }

    override fun onDestroy() {
        if (instance === this) instance = null
        super.onDestroy()
    }

    // Android 15-17 limit background data-sync services to six hours a day and
    // require a prompt stop here; the partial .part file stays for the next
    // resume.
    @TargetApi(35)
    override fun onTimeout(startId: Int, fgsType: Int) {
        stopForegroundCompat()
        try {
            stopSelf()
        } catch (_: Exception) {
            // Already stopping.
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> {
                stopForegroundCompat()
                notificationManager()?.let { manager ->
                    try {
                        manager.cancel(NOTIFICATION_ID)
                    } catch (_: Exception) {
                    }
                }
                stopSelf()
            }
            ACTION_COMPLETE -> {
                val title = intent?.getStringExtra(EXTRA_TITLE)?.take(160)?.ifEmpty { null }
                    ?: DEFAULT_COMPLETE_TITLE
                val detail = intent?.getStringExtra(EXTRA_DETAIL)?.take(240)?.ifEmpty { null }
                stopForegroundCompat()
                notificationManager()?.let { manager ->
                    try {
                        manager.cancel(NOTIFICATION_ID)
                    } catch (_: Exception) {
                    }
                }
                postCompleteNotification(
                    this,
                    title,
                    detail,
                    intent?.getStringExtra(EXTRA_PATH),
                    intent?.getStringExtra(EXTRA_VERSION),
                )
                stopSelf()
            }
            else -> {
                currentTitle = intent?.getStringExtra(EXTRA_TITLE)?.take(120)?.ifEmpty { null } ?: "正在下载更新"
                currentPercent = intent?.getIntExtra(EXTRA_PERCENT, -1) ?: -1
                currentDetail = intent?.getStringExtra(EXTRA_DETAIL)?.take(240)?.ifEmpty { null }
                val notification = buildProgressNotification(this, currentTitle, currentPercent, currentDetail, null, null)
                try {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                        startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
                    } else {
                        startForeground(NOTIFICATION_ID, notification)
                    }
                } catch (_: Exception) {
                    // Permission or foreground restrictions: the Dart download continues.
                }
            }
        }
        return START_NOT_STICKY
    }

    /** Updates the ongoing notification in place, without restarting the service. */
    fun updateProgress(title: String, percent: Int, detail: String?) {
        currentTitle = title.take(120).ifEmpty { "正在下载更新" }
        currentPercent = percent
        currentDetail = detail?.take(240)?.ifEmpty { null }
        val manager = notificationManager() ?: return
        try {
            manager.notify(
                NOTIFICATION_ID,
                buildProgressNotification(this, currentTitle, currentPercent, currentDetail, null, null),
            )
        } catch (_: Exception) {
            // No notification permission: the download itself is unaffected.
        }
    }

    private fun notificationManager(): NotificationManager? =
        getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager

    private fun stopForegroundCompat() {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                stopForeground(STOP_FOREGROUND_REMOVE)
            } else {
                @Suppress("DEPRECATION")
                stopForeground(true)
            }
        } catch (_: Exception) {
        }
    }

    companion object {
        private const val ACTION_START = "com.tudoukey.swipeflow.update_download.START"
        private const val ACTION_STOP = "com.tudoukey.swipeflow.update_download.STOP"
        private const val ACTION_COMPLETE = "com.tudoukey.swipeflow.update_download.COMPLETE"
        internal const val ACTION_OPEN = "com.tudoukey.swipeflow.update_download.OPEN"
        private const val EXTRA_TITLE = "title"
        private const val EXTRA_PERCENT = "percent"
        private const val EXTRA_DETAIL = "detail"
        private const val EXTRA_PATH = "path"
        private const val EXTRA_VERSION = "version"
        internal const val EXTRA_KIND = "kind"
        internal const val EXTRA_HANDLED = "update_download_handled"
        private const val CHANNEL_ID = "swipe_flow_update_download"
        private const val DONE_CHANNEL_ID = "swipe_flow_update_download_done"
        private const val NOTIFICATION_ID = 20260907
        private const val COMPLETE_NOTIFICATION_ID = 20260908
        // Notification ids in use (untagged notices share one namespace):
        // Recorder 20260906, Recorder alert 20260907 (tag record_alert:<id>),
        // Update progress 20260907, Update complete 20260908,
        // Offline progress 20260910, Offline complete 20260909,
        // LiveAlerts 20261008 (tag live_alert:<key>), FloatingMascot 20261224.
        private const val DEFAULT_COMPLETE_TITLE = "下载完成，点击安装"

        private var instance: UpdateDownloadService? = null

        private fun ensureChannels(manager: NotificationManager) {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
            if (manager.getNotificationChannel(CHANNEL_ID) == null) {
                manager.createNotificationChannel(
                    NotificationChannel(CHANNEL_ID, "更新下载", NotificationManager.IMPORTANCE_LOW).apply {
                        description = "应用内更新包的下载进度"
                        setShowBadge(false)
                    },
                )
            }
            if (manager.getNotificationChannel(DONE_CHANNEL_ID) == null) {
                manager.createNotificationChannel(
                    NotificationChannel(DONE_CHANNEL_ID, "更新下载完成", NotificationManager.IMPORTANCE_DEFAULT).apply {
                        description = "更新包下载完成后的安装提醒"
                    },
                )
            }
        }

        private fun openIntent(context: Context, kind: String, path: String?, version: String?): PendingIntent {
            val intent = Intent(context, MainActivity::class.java)
                .setAction(ACTION_OPEN)
                .putExtra(EXTRA_KIND, kind)
                .putExtra(EXTRA_PATH, path)
                .putExtra(EXTRA_VERSION, version)
                .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_NEW_TASK)
            val request = if (kind == "complete") 1 else 0
            return PendingIntent.getActivity(
                context,
                request,
                intent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
        }

        private fun buildProgressNotification(
            context: Context,
            title: String,
            percent: Int,
            detail: String?,
            path: String?,
            version: String?,
        ): Notification {
            val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
            if (manager != null) ensureChannels(manager)
            val builder = Notification.Builder(context, CHANNEL_ID)
                .setSmallIcon(android.R.drawable.stat_sys_download)
                .setContentTitle(title)
                .setContentIntent(openIntent(context, "progress", path, version))
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .setShowWhen(false)
                .setCategory(Notification.CATEGORY_PROGRESS)
            if (percent in 0..100) {
                builder.setContentText(detail ?: "$percent%")
                builder.setProgress(100, percent, false)
            } else {
                builder.setProgress(0, 0, true)
                if (!detail.isNullOrEmpty()) builder.setContentText(detail)
            }
            return builder.build()
        }

        private fun postCompleteNotification(
            context: Context,
            title: String,
            detail: String?,
            path: String?,
            version: String?,
        ) {
            val app = context.applicationContext
            val manager = app.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
            ensureChannels(manager)
            val builder = Notification.Builder(app, DONE_CHANNEL_ID)
                .setSmallIcon(android.R.drawable.stat_sys_download_done)
                .setContentTitle(title)
                .setContentIntent(openIntent(app, "complete", path, version))
                .setAutoCancel(true)
                .setOngoing(false)
                .setCategory(Notification.CATEGORY_STATUS)
            if (!detail.isNullOrEmpty()) {
                builder.setContentText(detail)
                builder.setStyle(Notification.BigTextStyle().bigText(detail))
            }
            try {
                manager.notify(COMPLETE_NOTIFICATION_ID, builder.build())
            } catch (_: Exception) {
                // Notifications refused: nothing else to do.
            }
        }

        /** Starts the foreground service, or updates its notification when already running. */
        fun start(context: Context, title: String, percent: Int, detail: String?) {
            val running = instance
            if (running != null) {
                running.updateProgress(title, percent, detail)
                return
            }
            val intent = Intent(context, UpdateDownloadService::class.java)
                .setAction(ACTION_START)
                .putExtra(EXTRA_TITLE, title)
                .putExtra(EXTRA_PERCENT, percent)
                .putExtra(EXTRA_DETAIL, detail)
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
            } catch (_: Exception) {
                // Background-start restrictions cannot break the Dart download.
            }
        }

        /** A progress update: notify in place when the service runs, else start it. */
        fun progress(context: Context, title: String, percent: Int, detail: String?) {
            val running = instance
            if (running != null) running.updateProgress(title, percent, detail) else start(context, title, percent, detail)
        }

        /** Replaces the progress notification with a clearable "tap to install" notification. */
        fun complete(context: Context, title: String, detail: String?, path: String?, version: String?) {
            val running = instance
            if (running != null) {
                val intent = Intent(context, UpdateDownloadService::class.java)
                    .setAction(ACTION_COMPLETE)
                    .putExtra(EXTRA_TITLE, title)
                    .putExtra(EXTRA_DETAIL, detail)
                    .putExtra(EXTRA_PATH, path)
                    .putExtra(EXTRA_VERSION, version)
                try {
                    context.startService(intent)
                    return
                } catch (_: Exception) {
                    // Fall through and post directly.
                }
                running.stopForegroundCompat()
                running.stopSelf()
            }
            val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
            try {
                manager?.cancel(NOTIFICATION_ID)
            } catch (_: Exception) {
            }
            postCompleteNotification(context, title, detail, path, version)
        }

        /** Removes the progress notification and stops the foreground service. */
        fun stop(context: Context) {
            val running = instance
            if (running != null) {
                try {
                    context.startService(
                        Intent(context, UpdateDownloadService::class.java).setAction(ACTION_STOP),
                    )
                } catch (_: Exception) {
                    running.stopForegroundCompat()
                    running.stopSelf()
                    val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
                    try {
                        manager?.cancel(NOTIFICATION_ID)
                    } catch (_: Exception) {
                    }
                }
            } else {
                val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
                try {
                    manager?.cancel(NOTIFICATION_ID)
                } catch (_: Exception) {
                }
            }
        }

        /** Removes the completed notification (the dialog shows the finished file). */
        fun clear(context: Context) {
            val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
            try {
                manager?.cancel(COMPLETE_NOTIFICATION_ID)
            } catch (_: Exception) {
            }
        }
    }
}

/**
 * Dart side: `swipe_flow/update_download` start/progress/complete/stop/clear
 * (Dart → native) and `tapped` (native → Dart, after `listenTaps`).
 */
internal class UpdateDownloadPlugin :
    FlutterPlugin,
    ActivityAware,
    PluginRegistry.NewIntentListener {
    private var channel: MethodChannel? = null
    private var context: Context? = null
    private var activity: ActivityPluginBinding? = null
    private var listening = false
    private val pendingTaps = mutableListOf<Map<String, Any?>>()

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, CHANNEL).also { channel ->
            channel.setMethodCallHandler { call, result ->
                val ctx = context
                if (ctx == null) {
                    result.success(null)
                    return@setMethodCallHandler
                }
                when (call.method) {
                    "listenTaps" -> {
                        listening = true
                        result.success(pendingTaps.toList())
                        pendingTaps.clear()
                    }
                    "start" -> {
                        val title = call.argument<String>("title") ?: "正在下载更新"
                        val percent = call.argument<Number>("percent")?.toInt() ?: -1
                        val detail = call.argument<String>("detail")
                        try {
                            UpdateDownloadService.start(ctx, title, percent, detail)
                        } catch (_: Exception) {
                        }
                        result.success(null)
                    }
                    "progress" -> {
                        val title = call.argument<String>("title") ?: "正在下载更新"
                        val percent = call.argument<Number>("percent")?.toInt() ?: -1
                        val detail = call.argument<String>("detail")
                        try {
                            UpdateDownloadService.progress(ctx, title, percent, detail)
                        } catch (_: Exception) {
                        }
                        result.success(null)
                    }
                    "complete" -> {
                        val title = call.argument<String>("title") ?: "下载完成，点击安装"
                        val detail = call.argument<String>("detail")
                        val path = call.argument<String>("path")
                        val version = call.argument<String>("version")
                        try {
                            UpdateDownloadService.complete(ctx, title, detail, path, version)
                        } catch (_: Exception) {
                        }
                        result.success(null)
                    }
                    "stop" -> {
                        try {
                            UpdateDownloadService.stop(ctx)
                        } catch (_: Exception) {
                        }
                        result.success(null)
                    }
                    "clear" -> {
                        try {
                            UpdateDownloadService.clear(ctx)
                        } catch (_: Exception) {
                        }
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        context = null
        listening = false
        pendingTaps.clear()
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding
        binding.addOnNewIntentListener(this)
        val intent = binding.activity.intent ?: return
        if (intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0) return
        receive(intent)
    }

    override fun onDetachedFromActivityForConfigChanges() = onDetachedFromActivity()

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        activity = binding
        binding.addOnNewIntentListener(this)
    }

    override fun onDetachedFromActivity() {
        activity?.removeOnNewIntentListener(this)
        activity = null
    }

    override fun onNewIntent(intent: Intent): Boolean {
        receive(intent)
        return false
    }

    private fun receive(intent: Intent) {
        if (intent.action != UpdateDownloadService.ACTION_OPEN) return
        if (intent.getBooleanExtra(UpdateDownloadService.EXTRA_HANDLED, false)) return
        intent.putExtra(UpdateDownloadService.EXTRA_HANDLED, true)
        val kind = intent.getStringExtra(UpdateDownloadService.EXTRA_KIND) ?: "progress"
        val tap = mapOf<String, Any?>(
            "kind" to kind,
            "path" to intent.getStringExtra("path"),
            "version" to intent.getStringExtra("version"),
        )
        if (listening) {
            channel?.invokeMethod("tapped", tap)
        } else {
            pendingTaps.add(tap)
        }
    }

    private companion object {
        const val CHANNEL = "swipe_flow/update_download"
    }
}
