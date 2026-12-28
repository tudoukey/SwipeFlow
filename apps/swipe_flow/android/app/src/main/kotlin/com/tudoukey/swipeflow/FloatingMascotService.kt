package com.tudoukey.swipeflow

import android.animation.Animator
import android.animation.AnimatorListenerAdapter
import android.animation.ValueAnimator
import android.annotation.TargetApi
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.content.res.Configuration
import android.graphics.PixelFormat
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.SystemClock
import android.provider.Settings
import android.util.DisplayMetrics
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import android.view.WindowInsets
import android.view.WindowManager
import android.view.animation.AccelerateDecelerateInterpolator
import android.view.animation.DecelerateInterpolator
import android.view.animation.LinearInterpolator
import android.view.animation.OvershootInterpolator
import android.widget.FrameLayout
import android.widget.ImageView
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.roundToInt
import kotlin.math.sin

/**
 * The system-wide animated floating mascot ("桌面动态挂件"): one of the two
 * chibi sprites (粉发小女孩 / 玻璃耳机小猫) floats above every app in a
 * `TYPE_APPLICATION_OVERLAY` window and lives a little life of its own with
 * plain [ValueAnimator]s — breathing float and stretch, a gentle head tilt,
 * squash & stretch on tap and a bouncy fade when switching. No video frames
 * and no extra dependencies.
 *
 * - Dragging follows the finger; letting go springs ([OvershootInterpolator])
 *   to the nearer side edge and remembers the place in SharedPreferences.
 *   Since 6.2.1+6043, a few seconds after resting at an edge the mascot sinks
 *   into that edge a little, leans inward, dims slightly and calms its
 *   breathing ("贴边趴着"); touching it wakes it, a tap on a peeking mascot
 *   just peeks it out again, a double tap swaps the mascot.
 * - A tap on the awake mascot bounces it and opens [MainActivity].
 * - Style `pink` / `cat` / `cycle`; in `cycle` the two take turns every
 *   3 minutes.
 * - Since 6.2.1+6043 it hides itself (root `View.GONE`, animations stopped)
 *   while the screen is landscape or the status bar is hidden (immersive
 *   fullscreen video / games), or while SwipeFlow itself reports immersive
 *   fullscreen ([setFullscreenHidden]), and comes back when that ends. No
 *   extra permission is used.
 * - A silent `dataSync` foreground notification ("刷流悬浮挂件运行中") keeps
 *   the process alive while the user is in other apps; tapping it hides the
 *   mascot. Android 13+ without the notification permission still works (the
 *   notification is simply not shown); a refused foreground start never
 *   crashes the app.
 *
 * Driven through [FloatingMascotPlugin]: [ACTION_SHOW], [ACTION_UPDATE]
 * (`style`, optional `size` in dp) and [ACTION_HIDE].
 */
class FloatingMascotService : Service() {
    private var windowManager: WindowManager? = null
    private var root: FrameLayout? = null
    private var image: ImageView? = null
    private var params: WindowManager.LayoutParams? = null
    private var foregroundStarted = false
    private var closing = false

    private val handler = Handler(Looper.getMainLooper())

    private var style = STYLE_CYCLE
    private var mascotIndex = 0
    private var sizeDp = DEFAULT_SIZE_DP

    // Transformed properties, combined by applyTransform().
    private var breathY = 0f
    private var breathScaleX = 1f
    private var breathScaleY = 1f
    private var tiltDeg = 0f
    private var bounceScaleX = 1f
    private var bounceScaleY = 1f
    private var bounceRotation = 0f

    private var lifeAnimator: ValueAnimator? = null
    private var tiltAnimator: ValueAnimator? = null
    private var bounceAnimator: ValueAnimator? = null
    private var snapAnimator: ValueAnimator? = null
    private var snapTargetSide = 0
    private var peekAnimator: ValueAnimator? = null
    private var switchFadeOut: ValueAnimator? = null
    private var switchFadeIn: ValueAnimator? = null
    private var switchToken = 0

    // Fullscreen / landscape hiding (6.2.1+6043).
    private var orientation = Configuration.ORIENTATION_PORTRAIT
    private var landscape = false
    private var statusBarVisible: Boolean? = null
    private var explicitHidden = false
    private var hiddenForFullscreen = false

    // Edge peek (6.2.1+6043): resting against a side edge, the mascot sinks
    // into that edge, leans inward, dims a little and calms its breathing.
    private var edgeSide = 0
    private var peeking = false
    private var peekFraction = 0f
    private var wokeFromPeek = false

    // Touch state: raw screen coordinates, the window follows the finger.
    private var downRawX = 0f
    private var downRawY = 0f
    private var startX = 0
    private var startY = 0
    private var dragging = false
    private var lastTapUp = 0L
    private var touchSlop = 0

    private val singleTapRunnable = Runnable { performTap() }

    private val peekRunnable = Runnable { startPeek() }

    private val cycleRunnable = object : Runnable {
        override fun run() {
            if (closing || style != STYLE_CYCLE) return
            switchMascot(1 - mascotIndex, animate = true)
            handler.postDelayed(this, CYCLE_INTERVAL_MS)
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        instance = this
        closing = false
        windowManager = getSystemService(Context.WINDOW_SERVICE) as? WindowManager
        orientation = resources.configuration.orientation
        landscape = orientation == Configuration.ORIENTATION_LANDSCAPE
        explicitHidden = explicitFullscreenHidden
        touchSlop = ViewConfiguration.get(this).scaledTouchSlop
        val prefs = prefs()
        sizeDp = prefs.getFloat(PREF_SIZE_DP, DEFAULT_SIZE_DP).coerceIn(MIN_SIZE_DP, MAX_SIZE_DP)
        style = normalizeStyle(prefs.getString(PREF_STYLE, STYLE_CYCLE))
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_HIDE -> {
                hideNow()
                return START_NOT_STICKY
            }
            ACTION_SHOW, ACTION_UPDATE -> {
                val data = intent ?: run {
                    stopSelf()
                    return START_NOT_STICKY
                }
                if (!canDrawOverlays()) {
                    // A startForegroundService() call must still see startForeground()
                    // before the service leaves, or Android complains.
                    startForegroundCompat()
                    hideNow()
                    return START_NOT_STICKY
                }
                startForegroundCompat()
                val requestedSize = if (data.hasExtra(EXTRA_SIZE)) {
                    data.getFloatExtra(EXTRA_SIZE, sizeDp).coerceIn(MIN_SIZE_DP, MAX_SIZE_DP)
                } else {
                    null
                }
                if (requestedSize != null && requestedSize != sizeDp) {
                    sizeDp = requestedSize
                    prefs().edit().putFloat(PREF_SIZE_DP, sizeDp).apply()
                }
                val requestedStyle = data.getStringExtra(EXTRA_STYLE)?.let(::normalizeStyle)
                if (requestedStyle != null) {
                    applyStyle(requestedStyle)
                } else if (root == null) {
                    applyStyle(style)
                }
                if (root == null) {
                    showOverlay()
                } else {
                    applySizeAndClamp()
                }
                return START_NOT_STICKY
            }
            else -> {
                // A null intent (system restart) is not ours to keep.
                if (root == null) stopSelf()
                return START_NOT_STICKY
            }
        }
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        val oldOrientation = orientation
        orientation = newConfig.orientation
        landscape = orientation == Configuration.ORIENTATION_LANDSCAPE
        if (orientation != oldOrientation) {
            // Re-learn the status bar from fresh insets after a rotation.
            statusBarVisible = null
            try {
                root?.requestApplyInsets()
            } catch (_: Exception) {
            }
        }
        updateFullscreenHidden()
        clampToScreen()
    }

    @TargetApi(35)
    override fun onTimeout(startId: Int, fgsType: Int) {
        // Android 15+: a dataSync foreground service has a 6-hour budget;
        // stop it cleanly so the system does not throw.
        hideNow()
    }

    override fun onDestroy() {
        cleanup()
        super.onDestroy()
    }

    private fun canDrawOverlays(): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.M || Settings.canDrawOverlays(this)

    private fun prefs() = getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    private fun windowPx(density: Float): Int = ((sizeDp + 2f * BOUNDS_PAD_DP) * density).roundToInt()

    private fun screenSize(): Pair<Int, Int> {
        val manager = windowManager ?: (getSystemService(Context.WINDOW_SERVICE) as? WindowManager)
        if (manager == null) return resources.displayMetrics.widthPixels to resources.displayMetrics.heightPixels
        @Suppress("DEPRECATION")
        val display = manager.defaultDisplay
        val metrics = DisplayMetrics()
        @Suppress("DEPRECATION")
        display.getRealMetrics(metrics)
        return metrics.widthPixels to metrics.heightPixels
    }

    private fun resourceOf(index: Int): Int =
        if (index == 0) R.drawable.mascot_pink_chibi else R.drawable.mascot_glass_cat

    private fun applyStyle(value: String) {
        val chosen = normalizeStyle(value)
        style = chosen
        prefs().edit().putString(PREF_STYLE, chosen).apply()
        val target = when (chosen) {
            STYLE_PINK -> 0
            STYLE_CAT -> 1
            else -> mascotIndex
        }
        handler.removeCallbacks(cycleRunnable)
        if (chosen == STYLE_CYCLE) handler.postDelayed(cycleRunnable, CYCLE_INTERVAL_MS)
        val img = image
        if (img == null) {
            mascotIndex = target
        } else if (target != mascotIndex) {
            switchMascot(target, animate = true)
        } else if (img.drawable == null) {
            img.setImageResource(resourceOf(mascotIndex))
        }
    }

    private fun applySizeAndClamp() {
        val view = root ?: return
        val layout = params ?: return
        val density = resources.displayMetrics.density
        val wanted = windowPx(density)
        if (layout.width != wanted || layout.height != wanted) {
            layout.width = wanted
            layout.height = wanted
        }
        clampToScreen()
        windowManager?.updateViewLayout(view, layout)
    }

    private fun clampToScreen() {
        val layout = params ?: return
        val view = root ?: return
        val (screenW, screenH) = screenSize()
        val maxX = max(0, screenW - layout.width)
        layout.x = layout.x.coerceIn(0, maxX)
        layout.y = layout.y.coerceIn(0, max(0, screenH - layout.height))
        if (!dragging) {
            if (edgeSide < 0) layout.x = 0
            if (edgeSide > 0) layout.x = maxX
        }
        windowManager?.updateViewLayout(view, layout)
        savePosition(layout.x, layout.y)
    }

    private fun showOverlay() {
        val manager = windowManager ?: return
        val density = resources.displayMetrics.density
        val winPx = windowPx(density)
        val (screenW, screenH) = screenSize()
        val prefs = prefs()
        val savedX = if (prefs.contains(PREF_X)) prefs.getInt(PREF_X, 0) else screenW - winPx
        val savedY = if (prefs.contains(PREF_Y)) prefs.getInt(PREF_Y, 0) else (screenH * 0.58f).roundToInt()
        val x = savedX.coerceIn(0, max(0, screenW - winPx))
        val y = savedY.coerceIn(0, max(0, screenH - winPx))

        val pad = (BOUNDS_PAD_DP * density).roundToInt()
        val rootView = FrameLayout(this)
        rootView.setPadding(pad, pad, pad, pad)
        val img = ImageView(this)
        img.scaleType = ImageView.ScaleType.FIT_CENTER
        img.setImageResource(resourceOf(mascotIndex))
        rootView.addView(
            img,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            ),
        )
        rootView.setOnTouchListener { _, event -> onTouch(event) }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            rootView.setOnApplyWindowInsetsListener { _, insets ->
                onWindowInsets(insets)
                insets
            }
        }

        @Suppress("DEPRECATION")
        val windowType = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
        } else {
            WindowManager.LayoutParams.TYPE_PHONE
        }
        val layout = WindowManager.LayoutParams(
            winPx,
            winPx,
            windowType,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS or
                WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
                WindowManager.LayoutParams.FLAG_HARDWARE_ACCELERATED,
            PixelFormat.TRANSLUCENT,
        ).apply {
            gravity = Gravity.TOP or Gravity.START
            this.x = x
            this.y = y
        }
        try {
            manager.addView(rootView, layout)
        } catch (_: Exception) {
            // Refused (the permission was taken away meanwhile): leave quietly.
            hideNow()
            return
        }
        root = rootView
        image = img
        params = layout
        edgeSide = edgeSideFor(x, max(0, screenW - winPx))
        applyTransform()
        updateFullscreenHidden()
        if (!hiddenForFullscreen) {
            startLifeAnimators()
            scheduleEdgePeek()
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            try {
                rootView.requestApplyInsets()
            } catch (_: Exception) {
            }
        }
        if (style == STYLE_CYCLE) {
            handler.removeCallbacks(cycleRunnable)
            handler.postDelayed(cycleRunnable, CYCLE_INTERVAL_MS)
        }
    }

    private fun applyTransform() {
        val img = image ?: return
        val density = resources.displayMetrics.density
        val peek = peekFraction.coerceIn(0f, 1f)
        val bodyPx = sizeDp * density
        val padPx = BOUNDS_PAD_DP * density
        img.translationX = edgeSide * (bodyPx * PEEK_INSET_FRACTION + padPx) * peek
        img.translationY = breathY
        img.scaleX = breathScaleX * bounceScaleX
        img.scaleY = breathScaleY * bounceScaleY
        img.rotation = tiltDeg + bounceRotation - edgeSide * PEEK_TILT_DEGREES * peek
        root?.alpha = 1f - PEEK_ALPHA_DROP * peek
    }

    private fun startLifeAnimators() {
        stopLifeAnimators()
        val density = resources.displayMetrics.density
        lifeAnimator = ValueAnimator.ofFloat(0f, 1f).apply {
            duration = BREATH_DURATION_MS
            repeatCount = ValueAnimator.INFINITE
            repeatMode = ValueAnimator.RESTART
            interpolator = LinearInterpolator()
            addUpdateListener { anim ->
                val phase = (anim.animatedFraction * 2.0 * PI).toFloat()
                val wave = sin(phase)
                val calm = 1f - PEEK_CALM * peekFraction.coerceIn(0f, 1f)
                breathY = wave * BREATH_TRAVEL_DP * density * calm
                breathScaleX = 1f + 0.045f * wave * calm
                breathScaleY = 1f - 0.032f * wave * calm
                applyTransform()
            }
            start()
        }
        tiltAnimator = ValueAnimator.ofFloat(0f, 1f).apply {
            duration = TILT_DURATION_MS
            repeatCount = ValueAnimator.INFINITE
            repeatMode = ValueAnimator.RESTART
            interpolator = AccelerateDecelerateInterpolator()
            addUpdateListener { anim ->
                val phase = (anim.animatedFraction * 2.0 * PI).toFloat()
                tiltDeg = sin(phase) * TILT_DEGREES * (1f - PEEK_CALM * peekFraction.coerceIn(0f, 1f))
                applyTransform()
            }
            start()
        }
    }

    private fun stopLifeAnimators() {
        lifeAnimator?.cancel()
        lifeAnimator = null
        tiltAnimator?.cancel()
        tiltAnimator = null
        breathY = 0f
        breathScaleX = 1f
        breathScaleY = 1f
        tiltDeg = 0f
        applyTransform()
    }

    private fun startBounce() {
        if (closing) return
        bounceAnimator?.cancel()
        bounceScaleX = 1f
        bounceScaleY = 1f
        bounceRotation = 0f
        bounceAnimator = ValueAnimator.ofFloat(0f, 1f).apply {
            duration = BOUNCE_DURATION_MS
            interpolator = LinearInterpolator()
            addUpdateListener { anim ->
                val t = anim.animatedValue as Float
                bounceScaleX = piecewise(BOUNCE_SCALE_X, t)
                bounceScaleY = piecewise(BOUNCE_SCALE_Y, t)
                bounceRotation = piecewise(BOUNCE_ROTATION, t)
                applyTransform()
            }
            addListener(object : AnimatorListenerAdapter() {
                override fun onAnimationEnd(animation: Animator) {
                    if (closing || bounceAnimator !== animation) return
                    bounceScaleX = 1f
                    bounceScaleY = 1f
                    bounceRotation = 0f
                    applyTransform()
                }
            })
            start()
        }
    }

    private fun piecewise(values: FloatArray, t: Float): Float {
        val scaled = t.coerceIn(0f, 1f) * (values.size - 1)
        val index = scaled.toInt().coerceAtMost(values.size - 2)
        val fraction = scaled - index
        return values[index] + (values[index + 1] - values[index]) * fraction
    }

    private fun switchMascot(index: Int, animate: Boolean) {
        val img = image
        if (img == null) {
            mascotIndex = index
            return
        }
        if (index == mascotIndex && img.drawable != null) return
        mascotIndex = index
        val resource = resourceOf(index)
        switchToken++
        val token = switchToken
        switchFadeOut?.cancel()
        switchFadeIn?.cancel()
        if (!animate) {
            img.alpha = 1f
            img.setImageResource(resource)
            return
        }
        switchFadeOut = ValueAnimator.ofFloat(img.alpha, 0f).apply {
            duration = SWITCH_FADE_OUT_MS
            addUpdateListener { anim -> img.alpha = anim.animatedValue as Float }
            addListener(object : AnimatorListenerAdapter() {
                override fun onAnimationEnd(animation: Animator) {
                    if (closing || token != switchToken) return
                    img.setImageResource(resource)
                    img.alpha = 0f
                    startBounce()
                    switchFadeIn?.cancel()
                    switchFadeIn = ValueAnimator.ofFloat(0f, 1f).apply {
                        duration = SWITCH_FADE_IN_MS
                        addUpdateListener { anim -> img.alpha = anim.animatedValue as Float }
                        start()
                    }
                }
            })
            start()
        }
    }

    private fun performTap() {
        if (closing) return
        startBounce()
        scheduleEdgePeek()
        try {
            val intent = Intent(this, MainActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            }
            startActivity(intent)
        } catch (_: Exception) {
            // Could not bring the app up; the mascot stays.
        }
    }

    private fun onTouch(event: MotionEvent): Boolean {
        val layout = params ?: return false
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                cancelSnap()
                handler.removeCallbacks(peekRunnable)
                handler.removeCallbacks(singleTapRunnable)
                dragging = false
                wokeFromPeek = peeking || peekFraction > 0f
                if (wokeFromPeek) {
                    // Touching a peeking mascot wakes it right away.
                    peeking = false
                    cancelPeekAnimator()
                    animatePeek(0f, WAKE_ANIM_MS)
                }
                downRawX = event.rawX
                downRawY = event.rawY
                startX = layout.x
                startY = layout.y
            }
            MotionEvent.ACTION_MOVE -> {
                val dx = event.rawX - downRawX
                val dy = event.rawY - downRawY
                if (!dragging && (abs(dx) > touchSlop || abs(dy) > touchSlop)) {
                    dragging = true
                    wokeFromPeek = false
                    edgeSide = 0
                    snapTargetSide = 0
                    peeking = false
                    cancelPeekAnimator()
                    peekFraction = 0f
                    applyTransform()
                    handler.removeCallbacks(singleTapRunnable)
                    lastTapUp = 0L
                }
                if (dragging) {
                    val view = root ?: return true
                    val (screenW, screenH) = screenSize()
                    layout.x = (startX + dx.roundToInt()).coerceIn(0, max(0, screenW - layout.width))
                    layout.y = (startY + dy.roundToInt()).coerceIn(0, max(0, screenH - layout.height))
                    windowManager?.updateViewLayout(view, layout)
                }
            }
            MotionEvent.ACTION_UP -> {
                if (dragging) {
                    dragging = false
                    snapToEdge()
                } else {
                    if (snapTargetSide != 0) {
                        // A tap stopped a snap on its way to the edge: finish
                        // the trip so the mascot never rests or peeks halfway.
                        settleToEdge(snapTargetSide)
                    }
                    val now = SystemClock.uptimeMillis()
                    if (lastTapUp != 0L && now - lastTapUp <= DOUBLE_TAP_MS) {
                        lastTapUp = 0L
                        handler.removeCallbacks(singleTapRunnable)
                        switchMascot(1 - mascotIndex, animate = true)
                        if (style == STYLE_CYCLE) {
                            handler.removeCallbacks(cycleRunnable)
                            handler.postDelayed(cycleRunnable, CYCLE_INTERVAL_MS)
                        }
                        scheduleEdgePeek()
                    } else if (wokeFromPeek) {
                        // First tap on a peeking mascot just peeks it out again
                        // and restarts the countdown; tap again to open SwipeFlow.
                        lastTapUp = now
                        scheduleEdgePeek()
                    } else {
                        lastTapUp = now
                        handler.removeCallbacks(singleTapRunnable)
                        handler.postDelayed(singleTapRunnable, DOUBLE_TAP_MS)
                    }
                    wokeFromPeek = false
                }
            }
            MotionEvent.ACTION_CANCEL -> {
                if (dragging) {
                    dragging = false
                    snapToEdge()
                } else if (snapTargetSide != 0) {
                    settleToEdge(snapTargetSide)
                }
                handler.removeCallbacks(singleTapRunnable)
                wokeFromPeek = false
                scheduleEdgePeek()
            }
        }
        return true
    }

    private fun snapToEdge() {
        val view = root ?: return
        val layout = params ?: return
        val (screenW, screenH) = screenSize()
        val targetSide = if (layout.x + layout.width / 2 < screenW / 2) -1 else 1
        val targetX = if (targetSide < 0) 0 else max(0, screenW - layout.width)
        val targetY = layout.y.coerceIn(0, max(0, screenH - layout.height))
        val fromX = layout.x
        val fromY = layout.y
        edgeSide = targetSide
        snapTargetSide = targetSide
        peeking = false
        cancelPeekAnimator()
        peekFraction = 0f
        applyTransform()
        handler.removeCallbacks(peekRunnable)
        cancelSnap()
        snapAnimator = ValueAnimator.ofFloat(0f, 1f).apply {
            duration = SNAP_DURATION_MS
            interpolator = OvershootInterpolator(0.9f)
            addUpdateListener { anim ->
                val t = anim.animatedValue as Float
                layout.x = (fromX + (targetX - fromX) * t).roundToInt()
                layout.y = (fromY + (targetY - fromY) * t).roundToInt()
                windowManager?.updateViewLayout(view, layout)
            }
            addListener(object : AnimatorListenerAdapter() {
                override fun onAnimationEnd(animation: Animator) {
                    if (closing || snapAnimator !== animation) return
                    snapAnimator = null
                    snapTargetSide = 0
                    layout.x = targetX
                    layout.y = targetY
                    windowManager?.updateViewLayout(view, layout)
                    savePosition(targetX, targetY)
                    scheduleEdgePeek()
                }
            })
            start()
        }
    }

    /** Stops a running snap; true when one was in flight. */
    private fun cancelSnap(): Boolean {
        val snapping = snapAnimator ?: return false
        snapAnimator = null
        snapping.cancel()
        return true
    }

    private fun edgeSideFor(x: Int, maxX: Int): Int = when {
        x <= 1 -> -1
        x >= maxX - 1 -> 1
        else -> 0
    }

    /** Pins the window to its resting side edge (after a rotation, resize or
     * interrupted snap); [forcedSide] overrides the side the centre suggests. */
    private fun settleToEdge(forcedSide: Int = 0) {
        val view = root ?: return
        val layout = params ?: return
        val (screenW, screenH) = screenSize()
        val side = if (forcedSide != 0) {
            forcedSide
        } else {
            if (layout.x + layout.width / 2 < screenW / 2) -1 else 1
        }
        edgeSide = side
        snapTargetSide = 0
        layout.x = if (side < 0) 0 else max(0, screenW - layout.width)
        layout.y = layout.y.coerceIn(0, max(0, screenH - layout.height))
        windowManager?.updateViewLayout(view, layout)
        savePosition(layout.x, layout.y)
    }

    // ---- Fullscreen / landscape hiding (6.2.1+6043) ----

    /**
     * Reads the status bar's visibility from the overlay's [WindowInsets]
     * (Android 11+). Only hides when the system actually reports a status
     * bar that is currently invisible; when the insets carry no status bar
     * information at all (some ROMs) the state stays unknown and the mascot
     * is not hidden by this signal.
     */
    @TargetApi(Build.VERSION_CODES.R)
    private fun onWindowInsets(insets: WindowInsets) {
        val statusBars = WindowInsets.Type.statusBars()
        val extent = insets.getInsetsIgnoringVisibility(statusBars)
        val known = extent.top > 0 || extent.bottom > 0 || extent.left > 0 || extent.right > 0
        val visible = if (known) insets.isVisible(statusBars) else null
        if (visible == statusBarVisible) return
        statusBarVisible = visible
        updateFullscreenHidden()
    }

    private fun applyExplicitFullscreenHidden(hidden: Boolean) {
        if (explicitHidden == hidden) return
        explicitHidden = hidden
        if (!hidden) statusBarVisible = null
        updateFullscreenHidden()
    }

    private fun updateFullscreenHidden() {
        val hide = landscape || statusBarVisible == false || explicitHidden
        if (hide == hiddenForFullscreen) return
        hiddenForFullscreen = hide
        val view = root ?: return
        if (hide) {
            // An interrupted snap finishes at the edge it was heading to, not
            // the half its frozen centre happens to be in.
            val targetSide = snapTargetSide
            val wasSnapping = cancelSnap()
            if (wasSnapping) settleToEdge(targetSide)
            cancelPeekAnimator()
            handler.removeCallbacks(peekRunnable)
            handler.removeCallbacks(singleTapRunnable)
            stopLifeAnimators()
            view.visibility = View.GONE
        } else {
            view.visibility = View.VISIBLE
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                try {
                    view.requestApplyInsets()
                } catch (_: Exception) {
                }
            }
            clampToScreen()
            startLifeAnimators()
            if (peeking) {
                animatePeek(1f, PEEK_ANIM_MS)
            } else {
                if (peekFraction > 0f) animatePeek(0f, WAKE_ANIM_MS)
                scheduleEdgePeek(PEEK_RESTORE_DELAY_MS)
            }
        }
    }

    // ---- Edge peek (6.2.1+6043) ----

    private fun isAtEdge(): Boolean {
        val layout = params ?: return false
        val (screenW, _) = screenSize()
        val maxX = max(0, screenW - layout.width)
        return when (edgeSide) {
            -1 -> layout.x <= 0
            1 -> layout.x >= maxX
            else -> false
        }
    }

    private fun scheduleEdgePeek(delayMs: Long = PEEK_DELAY_MS) {
        handler.removeCallbacks(peekRunnable)
        if (closing || hiddenForFullscreen || dragging || edgeSide == 0) return
        // A snap in flight schedules the peek itself once it lands.
        if (snapAnimator != null) return
        // If an interrupted snap left the mascot off its edge, finish that
        // trip first: never peek from the middle of the screen.
        if (!isAtEdge()) settleToEdge(if (snapTargetSide != 0) snapTargetSide else edgeSide)
        handler.postDelayed(peekRunnable, delayMs)
    }

    private fun startPeek() {
        if (closing || hiddenForFullscreen || dragging || edgeSide == 0) return
        if (snapAnimator != null) return
        if (peeking) return
        if (!isAtEdge()) settleToEdge(if (snapTargetSide != 0) snapTargetSide else edgeSide)
        peeking = true
        animatePeek(1f, PEEK_ANIM_MS)
    }

    private fun animatePeek(target: Float, durationMs: Long) {
        if (closing) return
        cancelPeekAnimator()
        val from = peekFraction
        if (from == target) {
            peekFraction = target
            applyTransform()
            return
        }
        peekAnimator = ValueAnimator.ofFloat(from, target).apply {
            duration = durationMs
            interpolator = DecelerateInterpolator()
            addUpdateListener { anim ->
                peekFraction = anim.animatedValue as Float
                applyTransform()
            }
            addListener(object : AnimatorListenerAdapter() {
                override fun onAnimationEnd(animation: Animator) {
                    if (peekAnimator !== animation) return
                    peekAnimator = null
                    peekFraction = target
                    applyTransform()
                }
            })
            start()
        }
    }

    private fun cancelPeekAnimator() {
        val animating = peekAnimator
        peekAnimator = null
        animating?.cancel()
    }

    private fun savePosition(x: Int, y: Int) {
        prefs().edit().putInt(PREF_X, x).putInt(PREF_Y, y).apply()
    }

    private fun startForegroundCompat() {
        if (foregroundStarted || closing) return
        val notification = buildNotification()
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
            foregroundStarted = true
        } catch (_: Exception) {
            // Notification refused or foreground start restricted: the overlay
            // still shows as long as the process lives.
        }
    }

    private fun stopForegroundCompat() {
        if (!foregroundStarted) return
        foregroundStarted = false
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

    private fun buildNotification(): Notification {
        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
        if (manager != null && manager.getNotificationChannel(CHANNEL_ID) == null) {
            manager.createNotificationChannel(
                NotificationChannel(CHANNEL_ID, "桌面动态挂件", NotificationManager.IMPORTANCE_MIN).apply {
                    description = "刷流桌面动态悬浮挂件运行中"
                    setSound(null, null)
                    enableVibration(false)
                    setShowBadge(false)
                },
            )
        }
        val hide = PendingIntent.getService(
            this,
            0,
            Intent(this, FloatingMascotService::class.java).setAction(ACTION_HIDE),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        return Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_playback)
            .setContentTitle("刷流悬浮挂件运行中")
            .setContentText("点按关闭")
            .setContentIntent(hide)
            .setOngoing(true)
            .setShowWhen(false)
            .setOnlyAlertOnce(true)
            .setCategory(Notification.CATEGORY_SERVICE)
            .build()
    }

    private fun hideNow() {
        cleanup()
        stopSelf()
    }

    private fun cleanup() {
        if (closing) return
        closing = true
        switchToken++
        handler.removeCallbacksAndMessages(null)
        lifeAnimator?.cancel()
        lifeAnimator = null
        tiltAnimator?.cancel()
        tiltAnimator = null
        bounceAnimator?.cancel()
        bounceAnimator = null
        snapAnimator?.cancel()
        snapAnimator = null
        peekAnimator?.cancel()
        peekAnimator = null
        peekFraction = 0f
        peeking = false
        edgeSide = 0
        snapTargetSide = 0
        wokeFromPeek = false
        hiddenForFullscreen = false
        statusBarVisible = null
        switchFadeOut?.cancel()
        switchFadeOut = null
        switchFadeIn?.cancel()
        switchFadeIn = null
        val view = root
        root = null
        image = null
        params = null
        if (view != null) {
            try {
                view.setOnTouchListener(null)
            } catch (_: Exception) {
            }
            try {
                windowManager?.removeViewImmediate(view)
            } catch (_: Exception) {
            }
        }
        stopForegroundCompat()
        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
        try {
            manager?.cancel(NOTIFICATION_ID)
        } catch (_: Exception) {
        }
        if (instance === this) instance = null
    }

    companion object {
        private const val ACTION_SHOW = "com.tudoukey.swipeflow.floating_mascot.SHOW"
        private const val ACTION_UPDATE = "com.tudoukey.swipeflow.floating_mascot.UPDATE"
        private const val ACTION_HIDE = "com.tudoukey.swipeflow.floating_mascot.HIDE"
        private const val EXTRA_STYLE = "style"
        private const val EXTRA_SIZE = "size"

        const val STYLE_PINK = "pink"
        const val STYLE_CAT = "cat"
        const val STYLE_CYCLE = "cycle"

        private const val PREFS = "swipe_flow_floating_mascot"
        private const val PREF_STYLE = "style"
        private const val PREF_SIZE_DP = "size_dp"
        private const val PREF_X = "x"
        private const val PREF_Y = "y"

        private const val CHANNEL_ID = "swipe_flow_mascot"
        private const val NOTIFICATION_ID = 20261224

        private const val DEFAULT_SIZE_DP = 56f
        private const val MIN_SIZE_DP = 36f
        private const val MAX_SIZE_DP = 120f
        private const val BOUNDS_PAD_DP = 8f

        private const val BREATH_DURATION_MS = 2600L
        private const val BREATH_TRAVEL_DP = 4f
        private const val TILT_DURATION_MS = 5600L
        private const val TILT_DEGREES = 6f
        private const val BOUNCE_DURATION_MS = 620L
        private const val SNAP_DURATION_MS = 320L
        private const val DOUBLE_TAP_MS = 300L
        private const val CYCLE_INTERVAL_MS = 180_000L
        private const val SWITCH_FADE_OUT_MS = 110L
        private const val SWITCH_FADE_IN_MS = 220L

        // Edge peek (6.2.1+6043): rest a moment at the edge, then sink into
        // it about a third of the body, lean inward, dim a touch and calm the
        // breathing.
        private const val PEEK_DELAY_MS = 2400L
        private const val PEEK_RESTORE_DELAY_MS = 500L
        private const val PEEK_ANIM_MS = 300L
        private const val WAKE_ANIM_MS = 180L
        private const val PEEK_INSET_FRACTION = 0.35f
        private const val PEEK_TILT_DEGREES = 10f
        private const val PEEK_ALPHA_DROP = 0.12f
        private const val PEEK_CALM = 0.6f

        private val BOUNCE_SCALE_X = floatArrayOf(1f, 1.18f, 0.90f, 1.08f, 0.97f, 1f)
        private val BOUNCE_SCALE_Y = floatArrayOf(1f, 0.84f, 1.13f, 0.94f, 1.03f, 1f)
        private val BOUNCE_ROTATION = floatArrayOf(0f, 8f, -6f, 4f, -1f, 0f)

        @Volatile
        private var instance: FloatingMascotService? = null

        @Volatile
        private var explicitFullscreenHidden = false

        /**
         * The app's own immersive fullscreen signal (6.2.1+6043): hides the
         * mascot while SwipeFlow plays fullscreen and brings it back after.
         */
        fun setFullscreenHidden(hidden: Boolean) {
            explicitFullscreenHidden = hidden
            instance?.applyExplicitFullscreenHidden(hidden)
        }

        private fun normalizeStyle(style: String?): String = when (style) {
            STYLE_PINK, STYLE_CAT, STYLE_CYCLE -> style
            else -> STYLE_CYCLE
        }

        /** Whether the mascot overlay service is alive in this process. */
        fun isRunning(): Boolean = instance != null

        /**
         * Shows the mascot with [style] (or updates the running one, without
         * starting a second foreground service); [sizeDp] changes the visual
         * size when given. Returns whether the start was accepted.
         */
        fun show(context: Context, style: String, sizeDp: Float? = null): Boolean {
            val running = instance != null
            val intent = Intent(context, FloatingMascotService::class.java)
                .setAction(if (running) ACTION_UPDATE else ACTION_SHOW)
                .putExtra(EXTRA_STYLE, normalizeStyle(style))
            if (sizeDp != null) intent.putExtra(EXTRA_SIZE, sizeDp.coerceIn(MIN_SIZE_DP, MAX_SIZE_DP))
            return try {
                if (!running && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
                true
            } catch (_: Exception) {
                false
            }
        }

        /** Changes the size of the running mascot (a no-op when it is not showing). */
        fun updateSize(context: Context, sizeDp: Float) {
            if (instance == null) return
            val intent = Intent(context, FloatingMascotService::class.java)
                .setAction(ACTION_UPDATE)
                .putExtra(EXTRA_SIZE, sizeDp.coerceIn(MIN_SIZE_DP, MAX_SIZE_DP))
            try {
                context.startService(intent)
            } catch (_: Exception) {
            }
        }

        /** Updates the running mascot's style (a no-op when it is not showing). */
        fun update(context: Context, style: String, sizeDp: Float? = null) {
            if (instance == null) return
            val intent = Intent(context, FloatingMascotService::class.java)
                .setAction(ACTION_UPDATE)
                .putExtra(EXTRA_STYLE, normalizeStyle(style))
            if (sizeDp != null) intent.putExtra(EXTRA_SIZE, sizeDp.coerceIn(MIN_SIZE_DP, MAX_SIZE_DP))
            try {
                context.startService(intent)
            } catch (_: Exception) {
            }
        }

        /** Hides the mascot and stops its service. */
        fun hide(context: Context) {
            val running = instance
            if (running != null) {
                try {
                    context.startService(Intent(context, FloatingMascotService::class.java).setAction(ACTION_HIDE))
                    return
                } catch (_: Exception) {
                    // Fall through to stopService.
                }
            }
            try {
                context.stopService(Intent(context, FloatingMascotService::class.java))
            } catch (_: Exception) {
            }
        }
    }
}
