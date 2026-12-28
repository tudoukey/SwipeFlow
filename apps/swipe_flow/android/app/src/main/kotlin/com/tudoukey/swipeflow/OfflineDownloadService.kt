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
import android.os.PowerManager
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodChannel

/**
 * Foreground lifetime of offline (video/episode) downloads. The queue
 * itself stays in Dart (DownloadEngine, resumable .part files); this
 * service only keeps the process and CPU awake while the app is in the
 * background or the screen is off, and shows progress in the
 * notification shade, so switching away no longer kills downloads.
 */
class OfflineDownloadService : Service() {
    private var wakeLock: PowerManager.WakeLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> {
                releaseWakeLock()
                stopForeground(STOP_FOREGROUND_REMOVE)
                stopSelf()
            }
            ACTION_COMPLETE -> {
                val title = intent.getStringExtra(EXTRA_TITLE)?.take(120)?.ifEmpty { null } ?: "下载完成"
                releaseWakeLock()
                stopForeground(STOP_FOREGROUND_REMOVE)
                val manager = getSystemService(NotificationManager::class.java)
                ensureChannel(manager)
                manager.notify(COMPLETE_NOTIFICATION_ID, buildNotification(title, 100, ongoing = false))
                stopSelf()
            }
            else -> {
                val title = intent?.getStringExtra(EXTRA_TITLE)?.take(120)?.ifEmpty { null } ?: "正在下载"
                val percent = intent?.getIntExtra(EXTRA_PERCENT, -1) ?: -1
                acquireWakeLock()
                val notification = buildNotification(title, percent, ongoing = true)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
                } else {
                    startForeground(NOTIFICATION_ID, notification)
                }
            }
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        releaseWakeLock()
        super.onDestroy()
    }

    // Android 15-17 limit background data-sync services to six hours a day and
    // require a prompt stop here; the partial .part file stays so the Dart
    // queue can resume it.
    @TargetApi(35)
    override fun onTimeout(startId: Int, fgsType: Int) {
        releaseWakeLock()
        try {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } catch (_: Exception) {
            // Already leaving foreground.
        }
        try {
            stopSelf()
        } catch (_: Exception) {
            // Already stopping.
        }
    }

    private fun acquireWakeLock() {
        if (wakeLock?.isHeld == true) return
        val power = getSystemService(PowerManager::class.java)
        wakeLock = power.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "swipeflow:offline_download").apply {
            setReferenceCounted(false)
            acquire(WAKE_LOCK_TIMEOUT_MS)
        }
    }

    private fun releaseWakeLock() {
        try {
            if (wakeLock?.isHeld == true) wakeLock?.release()
        } catch (_: Exception) {
        }
        wakeLock = null
    }

    private fun ensureChannel(manager: NotificationManager) {
        if (manager.getNotificationChannel(CHANNEL_ID) == null) {
            manager.createNotificationChannel(
                NotificationChannel(CHANNEL_ID, "离线下载", NotificationManager.IMPORTANCE_LOW).apply {
                    description = "剧集与视频的离线下载进度"
                },
            )
        }
    }

    private fun buildNotification(title: String, percent: Int, ongoing: Boolean): Notification {
        val manager = getSystemService(NotificationManager::class.java)
        ensureChannel(manager)
        val open = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val builder = Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(
                if (ongoing) android.R.drawable.stat_sys_download else android.R.drawable.stat_sys_download_done,
            )
            .setContentTitle(title)
            .setContentIntent(open)
            .setOngoing(ongoing)
            .setAutoCancel(!ongoing)
            .setOnlyAlertOnce(true)
        if (ongoing) {
            if (percent in 0..100) {
                builder.setContentText("$percent%")
                builder.setProgress(100, percent, false)
            } else {
                builder.setProgress(0, 0, true)
            }
        }
        return builder.build()
    }

    companion object {
        private const val ACTION_START = "com.tudoukey.swipeflow.offline_download.START"
        private const val ACTION_STOP = "com.tudoukey.swipeflow.offline_download.STOP"
        private const val ACTION_COMPLETE = "com.tudoukey.swipeflow.offline_download.COMPLETE"
        private const val EXTRA_TITLE = "title"
        private const val EXTRA_PERCENT = "percent"
        private const val CHANNEL_ID = "swipe_flow_offline_download"
        private const val NOTIFICATION_ID = 20260910
        private const val COMPLETE_NOTIFICATION_ID = 20260909
        // Notification ids in use (untagged notices share one namespace):
        // Recorder 20260906, Recorder alert 20260907 (tag record_alert:<id>),
        // Update progress 20260907, Update complete 20260908,
        // Offline progress 20260910, Offline complete 20260909,
        // LiveAlerts 20261008 (tag live_alert:<key>), FloatingMascot 20261224.
        private const val WAKE_LOCK_TIMEOUT_MS = 6L * 60L * 60L * 1000L

        fun start(context: Context, title: String, percent: Int) {
            val intent = Intent(context, OfflineDownloadService::class.java)
                .setAction(ACTION_START)
                .putExtra(EXTRA_TITLE, title)
                .putExtra(EXTRA_PERCENT, percent)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        }

        fun stop(context: Context) {
            context.startService(
                Intent(context, OfflineDownloadService::class.java).setAction(ACTION_STOP),
            )
        }

        fun complete(context: Context, title: String) {
            context.startService(
                Intent(context, OfflineDownloadService::class.java)
                    .setAction(ACTION_COMPLETE)
                    .putExtra(EXTRA_TITLE, title),
            )
        }
    }
}

/** Dart side: `swipe_flow/offline_download` start/progress/stop/complete. */
internal class OfflineDownloadPlugin : FlutterPlugin {
    private var channel: MethodChannel? = null
    private var context: Context? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, CHANNEL).also { channel ->
            channel.setMethodCallHandler { call, result ->
                val ctx = context
                if (ctx == null) {
                    result.success(null)
                    return@setMethodCallHandler
                }
                val title = call.argument<String>("title") ?: "正在下载"
                val percent = call.argument<Number>("percent")?.toInt() ?: -1
                try {
                    when (call.method) {
                        "start", "progress" -> OfflineDownloadService.start(ctx, title, percent)
                        "stop" -> OfflineDownloadService.stop(ctx)
                        "complete" -> OfflineDownloadService.complete(ctx, title)
                        else -> {
                            result.notImplemented()
                            return@setMethodCallHandler
                        }
                    }
                } catch (_: Exception) {
                    // Background-start restrictions must never break the
                    // download itself; Dart keeps downloading.
                }
                result.success(null)
            }
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        context = null
    }

    private companion object {
        const val CHANNEL = "swipe_flow/offline_download"
    }
}
