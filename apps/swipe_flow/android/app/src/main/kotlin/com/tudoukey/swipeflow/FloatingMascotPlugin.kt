package com.tudoukey.swipeflow

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * `swipe_flow/floating_mascot` (桌面动态挂件):
 * - `canDrawOverlays`: whether "显示在其他应用的上层" is given;
 * - `requestOverlayPermission`: opens the system's page for this app;
 * - `start {style, size?}`: starts (or updates) [FloatingMascotService];
 *   false without the overlay permission or when the start is refused;
 * - `stop`: hides the mascot and stops the service;
 * - `updateStyle {style, size?}`: updates the running mascot;
 * - `updateSize {size}`: changes the size (dp, 36..120, 56 by default) of the
 *   running mascot;
 * - `setFullscreenHidden {hidden}`: hides the mascot while SwipeFlow itself
 *   plays immersive fullscreen and brings it back afterwards (6.2.1+6043);
 * - `isRunning`: whether the service is alive in this process.
 */
internal class FloatingMascotPlugin : FlutterPlugin, ActivityAware, MethodChannel.MethodCallHandler {
    private var channel: MethodChannel? = null
    private var context: Context? = null
    private var activity: ActivityPluginBinding? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, CHANNEL).also { it.setMethodCallHandler(this) }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        context = null
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding
    }

    override fun onDetachedFromActivityForConfigChanges() {
        activity = null
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        activity = binding
    }

    override fun onDetachedFromActivity() {
        activity = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val ctx = context
        if (ctx == null) {
            result.success(null)
            return
        }
        when (call.method) {
            "canDrawOverlays" -> result.success(canDrawOverlays(ctx))
            "requestOverlayPermission" -> result.success(requestOverlayPermission(ctx))
            "start" -> {
                if (!canDrawOverlays(ctx)) {
                    result.success(false)
                    return
                }
                val style = call.argument<String>("style") ?: FloatingMascotService.STYLE_CYCLE
                val size = call.argument<Number>("size")?.toFloat()
                result.success(FloatingMascotService.show(ctx, style, size))
            }
            "stop" -> {
                FloatingMascotService.hide(ctx)
                result.success(null)
            }
            "updateStyle" -> {
                val style = call.argument<String>("style") ?: FloatingMascotService.STYLE_CYCLE
                val size = call.argument<Number>("size")?.toFloat()
                FloatingMascotService.update(ctx, style, size)
                result.success(null)
            }
            "updateSize" -> {
                val size = call.argument<Number>("size")?.toFloat()
                if (size != null) FloatingMascotService.updateSize(ctx, size)
                result.success(null)
            }
            "setFullscreenHidden" -> {
                val hidden = call.argument<Boolean>("hidden") ?: false
                FloatingMascotService.setFullscreenHidden(hidden)
                result.success(null)
            }
            "isRunning" -> result.success(FloatingMascotService.isRunning())
            else -> result.notImplemented()
        }
    }

    private fun canDrawOverlays(context: Context): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.M || Settings.canDrawOverlays(context)

    private fun requestOverlayPermission(context: Context): Boolean {
        val host: Context = activity?.activity ?: context
        return try {
            val intent = Intent(
                Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                Uri.parse("package:${context.packageName}"),
            )
            if (host !is Activity) intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            host.startActivity(intent)
            true
        } catch (_: Exception) {
            false
        }
    }

    private companion object {
        const val CHANNEL = "swipe_flow/floating_mascot"
    }
}
