# ===== PART 4b of 6: Android agent - screen, control, service, UI =====
# RemoteCare - run from the remotecare folder (PowerShell 5.1 or 7+)
$ErrorActionPreference = "Stop"
function W([string]$Path, [string]$Text) {
    $full = Join-Path (Get-Location) $Path
    $dir = Split-Path $full -Parent
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    if ($Text.Length -gt 0) { $Text = $Text.Replace("`r`n", "`n") + "`n" }
    [System.IO.File]::WriteAllText($full, $Text, (New-Object System.Text.UTF8Encoding($false)))
    Write-Host "created $Path"
}

W 'mobile\android\build.gradle.kts' @'
plugins {
    id("com.android.application") version "8.5.2" apply false
    id("org.jetbrains.kotlin.android") version "2.0.21" apply false
}
'@

W 'mobile\android\app\src\main\AndroidManifest.xml' @'
<?xml version="1.0" encoding="utf-8"?>
<manifest xmlns:android="http://schemas.android.com/apk/res/android">

    <uses-permission android:name="android.permission.INTERNET" />
    <uses-permission android:name="android.permission.ACCESS_NETWORK_STATE" />
    <uses-permission android:name="android.permission.FOREGROUND_SERVICE" />
    <uses-permission android:name="android.permission.FOREGROUND_SERVICE_MEDIA_PROJECTION" />
    <uses-permission android:name="android.permission.FOREGROUND_SERVICE_SPECIAL_USE" />
    <uses-permission android:name="android.permission.POST_NOTIFICATIONS" />
    <uses-permission android:name="android.permission.RECEIVE_BOOT_COMPLETED" />
    <uses-permission android:name="android.permission.WAKE_LOCK" />
    <uses-permission android:name="android.permission.MANAGE_EXTERNAL_STORAGE" />
    <uses-permission android:name="android.permission.READ_EXTERNAL_STORAGE" android:maxSdkVersion="32" />
    <uses-permission android:name="android.permission.WRITE_EXTERNAL_STORAGE" android:maxSdkVersion="29" />

    <application
        android:label="@string/app_name"
        android:icon="@drawable/ic_agent"
        android:allowBackup="false"
        android:requestLegacyExternalStorage="true">

        <activity
            android:name=".MainActivity"
            android:exported="true"
            android:launchMode="singleTop">
            <intent-filter>
                <action android:name="android.intent.action.MAIN" />
                <category android:name="android.intent.category.LAUNCHER" />
            </intent-filter>
        </activity>

        <service
            android:name=".AgentService"
            android:exported="false"
            android:foregroundServiceType="mediaProjection|specialUse">
            <property
                android:name="android.app.PROPERTY_SPECIAL_USE_FGS_SUBTYPE"
                android:value="Remote IT support agent: keeps the connection to the organisation's support console" />
        </service>

        <service
            android:name=".ControlService"
            android:exported="true"
            android:label="@string/control_service_label"
            android:permission="android.permission.BIND_ACCESSIBILITY_SERVICE">
            <intent-filter>
                <action android:name="android.accessibilityservice.AccessibilityService" />
            </intent-filter>
            <meta-data
                android:name="android.accessibilityservice"
                android:resource="@xml/accessibility_service_config" />
        </service>

        <receiver
            android:name=".BootReceiver"
            android:exported="true">
            <intent-filter>
                <action android:name="android.intent.action.BOOT_COMPLETED" />
            </intent-filter>
        </receiver>
    </application>
</manifest>
'@

W 'mobile\android\gradle\wrapper\gradle-wrapper.properties' @'
distributionBase=GRADLE_USER_HOME
distributionPath=wrapper/dists
distributionUrl=https\://services.gradle.org/distributions/gradle-8.7-bin.zip
networkTimeout=10000
validateDistributionUrl=true
zipStoreBase=GRADLE_USER_HOME
zipStorePath=wrapper/dists
'@

W 'mobile\android\app\src\main\java\com\remotecare\agent\ScreenCapture.kt' @'
package com.remotecare.agent

import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.PixelFormat
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.ImageReader
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.os.Handler
import android.os.HandlerThread
import android.os.SystemClock
import android.util.DisplayMetrics
import android.view.WindowManager
import java.util.concurrent.TimeUnit
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock

/**
 * Owns the MediaProjection (the user's "start recording/casting" approval) and the
 * VirtualDisplay -> ImageReader pipeline.  Android only produces a new image when the
 * screen content changes, so an idle screen costs (almost) nothing.
 */
object ScreenCapture {
    private const val MAX_SIDE = 1600
    private var projection: MediaProjection? = null
    private var display: VirtualDisplay? = null
    private var reader: ImageReader? = null
    private var thread: HandlerThread? = null
    private val lock = ReentrantLock()
    private val activated = lock.newCondition()

    @Volatile var dirty = false
        private set
    @Volatile var generation = 0L
        private set
    var width = 0
        private set
    var height = 0
        private set
    /** Last captured frame (kept for key frames / newly attached viewers). */
    var lastFrame: Bitmap? = null
        private set
    var onStateChanged: ((Boolean) -> Unit)? = null

    val active: Boolean get() = projection != null

    @Suppress("DEPRECATION")
    fun realMetrics(ctx: Context): DisplayMetrics {
        val dm = DisplayMetrics()
        ctx.getSystemService(WindowManager::class.java).defaultDisplay.getRealMetrics(dm)
        return dm
    }

    fun start(ctx: Context, resultCode: Int, data: Intent) {
        stop()
        val mpm = ctx.getSystemService(MediaProjectionManager::class.java)
        val mp = mpm.getMediaProjection(resultCode, data) ?: return
        val ht = HandlerThread("rc-capture")
        ht.start()
        val handler = Handler(ht.looper)
        // Android 14 requires the callback to be registered before createVirtualDisplay()
        mp.registerCallback(object : MediaProjection.Callback() {
            override fun onStop() {
                stop()
            }
        }, handler)
        val dm = realMetrics(ctx)
        val scale = minOf(1.0, MAX_SIDE.toDouble() / maxOf(dm.widthPixels, dm.heightPixels))
        val w = ((dm.widthPixels * scale).toInt() / 2) * 2
        val h = ((dm.heightPixels * scale).toInt() / 2) * 2
        val ir = ImageReader.newInstance(w, h, PixelFormat.RGBA_8888, 2)
        ir.setOnImageAvailableListener({ dirty = true }, handler)
        val vd = mp.createVirtualDisplay("RemoteCare", w, h, dm.densityDpi,
            DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR, ir.surface, null, handler)
        lock.withLock {
            projection = mp
            display = vd
            reader = ir
            thread = ht
            width = w
            height = h
            dirty = true
            activated.signalAll()
        }
        onStateChanged?.invoke(true)
    }

    fun stop() {
        val mp: MediaProjection?
        lock.withLock {
            mp = projection
            projection = null
            try { display?.release() } catch (_: Exception) { }
            try { reader?.close() } catch (_: Exception) { }
            thread?.quitSafely()
            display = null
            reader = null
            thread = null
            lastFrame = null
        }
        if (mp != null) {
            try { mp.stop() } catch (_: Exception) { }
            onStateChanged?.invoke(false)
        }
    }

    /** Blocks until the user has granted screen capture (or the timeout expires). */
    fun awaitActive(timeoutMs: Long): Boolean {
        val end = SystemClock.uptimeMillis() + timeoutMs
        lock.withLock {
            while (projection == null) {
                val left = end - SystemClock.uptimeMillis()
                if (left <= 0) break
                activated.await(left, TimeUnit.MILLISECONDS)
            }
            return projection != null
        }
    }

    /** Grabs the newest image if the screen changed since the last call. */
    fun poll(): Boolean {
        if (!dirty) return false
        lock.withLock {
            val ir = reader ?: return false
            dirty = false
            val img = try { ir.acquireLatestImage() } catch (e: Exception) { null } ?: return false
            try {
                val plane = img.planes[0]
                val pixelStride = plane.pixelStride
                val rowPadding = plane.rowStride - pixelStride * img.width
                val padded = Bitmap.createBitmap(img.width + rowPadding / pixelStride, img.height,
                    Bitmap.Config.ARGB_8888)
                padded.copyPixelsFromBuffer(plane.buffer)
                lastFrame = if (rowPadding == 0) padded else Bitmap.createBitmap(padded, 0, 0, img.width, img.height)
                generation++
                return true
            } finally {
                img.close()
            }
        }
    }
}
'@

W 'mobile\android\app\src\main\java\com\remotecare\agent\ScreenSessions.kt' @'
package com.remotecare.agent

import android.accessibilityservice.AccessibilityService
import android.graphics.Bitmap
import android.graphics.PointF
import android.os.SystemClock
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import kotlin.math.abs

/**
 * screen.* and input.* methods.  Frames are sent as a single full-frame JPEG rectangle
 * (Android only delivers frames when the screen changes), with the same ack-based flow
 * control as the desktop agent.
 */
class ScreenSessions(private val conn: AgentConnection) {
    private class Session(val id: String, var control: Boolean, var fps: Double, var quality: Int, var scale: Double) {
        @Volatile var inflight = 0
        @Volatile var lastAckTime = SystemClock.uptimeMillis()
        @Volatile var sentGeneration = -1L
        @Volatile var forceKey = true
        var seq = 0L
    }

    private val sessions = ConcurrentHashMap<String, Session>()
    @Volatile private var sender: Thread? = null

    // gesture being assembled from mouse down/move/up events
    private val stroke = ArrayList<PointF>()
    private var strokeStart = 0L

    fun register(c: AgentConnection) {
        c.method("screen.monitors", "screen") { _, _ ->
            val dm = ScreenCapture.realMetrics(c.context)
            val m = JSONObject().put("index", 1).put("left", 0).put("top", 0)
                .put("width", dm.widthPixels).put("height", dm.heightPixels)
                .put("label", "Device screen (${dm.widthPixels}x${dm.heightPixels})")
            Pair(JSONObject().put("monitors", JSONArray().put(m).put(JSONObject(m.toString()).put("index", 0)
                .put("label", "Device screen"))).put("warning", JSONObject.NULL), ByteArray(0))
        }
        c.method("screen.start") { p, _ -> start(p) }
        c.method("screen.set_control") { p, _ ->
            val s = sessions[p.optString("session")] ?: throw IllegalArgumentException("no such screen session")
            if (p.optBoolean("control")) requireControl()
            s.control = p.optBoolean("control")
            Pair(JSONObject().put("control", s.control), ByteArray(0))
        }
        c.method("screen.stop") { p, _ ->
            sessions.remove(p.optString("session"))
            Pair(JSONObject(), ByteArray(0))
        }
        c.method("clipboard.get", "clipboard") { _, _ ->
            throw UnsupportedOperationException("Android does not allow background apps to read the clipboard")
        }
        c.method("clipboard.set") { p, _ ->
            val cm = c.context.getSystemService(android.content.ClipboardManager::class.java)
            cm.setPrimaryClip(android.content.ClipData.newPlainText("RemoteCare", p.optString("text")))
            Pair(JSONObject(), ByteArray(0))
        }
        c.notification("screen.ack") { p, _ ->
            sessions[p.optString("session")]?.let {
                it.inflight = maxOf(0, it.inflight - 1)
                it.lastAckTime = SystemClock.uptimeMillis()
            }
        }
        c.notification("screen.config") { p, _ ->
            sessions[p.optString("session")]?.let { s ->
                if (p.has("fps")) s.fps = p.getDouble("fps").coerceIn(0.5, 30.0)
                if (p.has("quality")) s.quality = p.getInt("quality").coerceIn(5, 95)
                if (p.has("scale")) s.scale = p.getDouble("scale").coerceIn(0.1, 1.0)
                s.forceKey = true
            }
        }
        c.notification("screen.refresh") { p, _ -> sessions[p.optString("session")]?.forceKey = true }
        c.notification("input.mouse") { p, _ -> if (controlling(p)) mouse(p) }
        c.notification("input.key") { p, _ -> if (controlling(p)) key(p.optString("key"), p.optBoolean("down", true)) }
        c.notification("input.text") { p, _ -> if (controlling(p)) ControlService.instance?.typeText(p.optString("text")) }
        c.notification("input.combo") { p, _ -> if (controlling(p)) combo(p.optJSONArray("keys") ?: JSONArray()) }
        c.notification("input.action") { p, _ -> if (controlling(p)) action(p.optString("action")) }
    }

    private fun requireControl() {
        if (ControlService.instance == null) {
            conn.context.notifyUser("Remote control requested",
                "Open RemoteCare and enable 'Remote control' (Accessibility) to let support control this device.")
            throw DeniedException("remote control is not enabled on the device: the user must enable the " +
                "'RemoteCare remote control' accessibility service (view-only works without it)")
        }
    }

    private fun start(p: JSONObject): Pair<JSONObject, ByteArray> {
        val control = p.optBoolean("control")
        if (control) requireControl()
        if (!ScreenCapture.active) {
            // Android requires the user's explicit approval (system dialog) for every capture session.
            conn.context.requestScreenCapture()
            if (!ScreenCapture.awaitActive(120_000)) {
                throw DeniedException("the user did not allow screen sharing on the device")
            }
        }
        val id = UUID.randomUUID().toString().replace("-", "").substring(0, 12)
        sessions[id] = Session(id, control, p.optDouble("fps", 10.0), p.optInt("quality", 65), p.optDouble("scale", 1.0))
        conn.context.notifyUser("Screen shared", "Your support team is " +
            (if (control) "viewing and controlling" else "viewing") + " your screen.")
        ensureSender()
        return Pair(JSONObject().put("session", id).put("control", control).put("warning", JSONObject.NULL), ByteArray(0))
    }

    private fun controlling(p: JSONObject): Boolean = sessions[p.optString("session")]?.control == true

    @Synchronized
    private fun ensureSender() {
        if (sender?.isAlive == true) return
        sender = Thread({ sendLoop() }, "rc-screen").also { it.start() }
    }

    private fun sendLoop() {
        while (sessions.isNotEmpty() && ScreenCapture.active) {
            val maxFps = sessions.values.maxOfOrNull { it.fps } ?: 10.0
            val t0 = SystemClock.uptimeMillis()
            ScreenCapture.poll()
            val frame = ScreenCapture.lastFrame
            if (frame != null) {
                for (s in sessions.values) {
                    if (s.inflight >= 2 && SystemClock.uptimeMillis() - s.lastAckTime > 3000) {
                        s.inflight = 0          // viewer stalled: resync
                        s.forceKey = true
                    }
                    if (s.inflight >= 2) continue
                    if (s.sentGeneration == ScreenCapture.generation && !s.forceKey) continue
                    val jpeg = encode(frame, s.scale, s.quality)
                    val w = (frame.width * s.scale).toInt().coerceAtLeast(1)
                    val h = (frame.height * s.scale).toInt().coerceAtLeast(1)
                    s.seq++
                    val data = JSONObject().put("session", s.id).put("seq", s.seq).put("w", w).put("h", h)
                        .put("key", true).put("cursor", JSONObject.NULL)
                        .put("rects", JSONArray().put(JSONArray().put(0).put(0).put(w).put(h).put(jpeg.size)))
                    if (!conn.sendEvent("screen.frame", data, jpeg)) return
                    s.inflight++
                    s.sentGeneration = ScreenCapture.generation
                    s.forceKey = false
                }
            }
            val wait = (1000.0 / maxFps).toLong() - (SystemClock.uptimeMillis() - t0)
            try { Thread.sleep(maxOf(5L, wait)) } catch (_: InterruptedException) { return }
        }
        for (s in sessions.values) {
            conn.sendEvent("screen.stopped", JSONObject().put("session", s.id).put("reason", "screen sharing stopped on the device"))
        }
        sessions.clear()
    }

    private fun encode(src: Bitmap, scale: Double, quality: Int): ByteArray {
        val bmp = if (scale < 0.999) Bitmap.createScaledBitmap(src, (src.width * scale).toInt().coerceAtLeast(1),
            (src.height * scale).toInt().coerceAtLeast(1), true) else src
        val bos = ByteArrayOutputStream()
        bmp.compress(Bitmap.CompressFormat.JPEG, quality, bos)
        return bos.toByteArray()
    }

    fun stopAll() {
        sessions.clear()
    }

    // ------------------------------------------------------------------ input
    private fun mouse(p: JSONObject) {
        val svc = ControlService.instance ?: return
        val size = svc.screenSize()
        val pos = if (p.has("x") && p.has("y"))
            PointF((p.getDouble("x") * (size.x - 1)).toFloat(), (p.getDouble("y") * (size.y - 1)).toFloat())
        else stroke.lastOrNull() ?: PointF(size.x / 2f, size.y / 2f)
        val button = p.optString("button", "left")
        when (p.optString("action", "move")) {
            "down" -> if (button == "left") {
                synchronized(stroke) {
                    stroke.clear()
                    stroke.add(pos)
                    strokeStart = SystemClock.uptimeMillis()
                }
            }
            "move" -> synchronized(stroke) {
                if (stroke.isNotEmpty()) {
                    val last = stroke.last()
                    if (abs(last.x - pos.x) + abs(last.y - pos.y) > 4) stroke.add(pos)
                }
            }
            "up" -> when (button) {
                "left" -> synchronized(stroke) {
                    if (stroke.isEmpty()) return
                    stroke.add(pos)
                    val held = SystemClock.uptimeMillis() - strokeStart
                    val first = stroke.first()
                    val moved = stroke.any { abs(it.x - first.x) + abs(it.y - first.y) > 12 }
                    if (!moved) svc.tap(first, if (held > 600) held.coerceAtMost(3000) else 60)
                    else svc.swipe(ArrayList(stroke), held.coerceIn(120, 5000))
                    stroke.clear()
                }
                "right" -> svc.performGlobalAction(AccessibilityService.GLOBAL_ACTION_BACK)
                "middle" -> svc.performGlobalAction(AccessibilityService.GLOBAL_ACTION_HOME)
            }
            "click" -> svc.tap(pos, 60)
            "scroll" -> {
                val dy = p.optInt("dy", 0)
                val dx = p.optInt("dx", 0)
                val ex = (pos.x + dx * size.x * 0.25f).coerceIn(1f, size.x - 2f)
                val ey = (pos.y + dy * size.y * 0.2f).coerceIn(1f, size.y - 2f)
                svc.swipe(arrayListOf(pos, PointF(ex, ey)), 250)
            }
        }
    }

    private fun key(name: String, down: Boolean) {
        if (!down) return
        val svc = ControlService.instance ?: return
        when (name) {
            "backspace" -> svc.backspace()
            "delete" -> svc.backspace()
            "enter" -> svc.enter()
            "esc" -> svc.performGlobalAction(AccessibilityService.GLOBAL_ACTION_BACK)
            "space" -> svc.typeText(" ")
            "tab" -> svc.typeText("\t")
            "cmd" -> svc.performGlobalAction(AccessibilityService.GLOBAL_ACTION_HOME)
            else -> if (name.length == 1) svc.typeText(name)
        }
    }

    private fun combo(keys: JSONArray) {
        val k = (0 until keys.length()).map { keys.getString(it) }
        val svc = ControlService.instance ?: return
        when {
            k == listOf("alt", "tab") || k == listOf("cmd", "tab") -> svc.performGlobalAction(AccessibilityService.GLOBAL_ACTION_RECENTS)
            k == listOf("alt", "f4") -> svc.performGlobalAction(AccessibilityService.GLOBAL_ACTION_BACK)
            k.firstOrNull() == "cmd" && k.size == 1 -> svc.performGlobalAction(AccessibilityService.GLOBAL_ACTION_HOME)
            k == listOf("cmd", "l") -> action("lock_screen")
            k == listOf("print_screen") -> action("screenshot")
        }
    }

    private fun action(name: String) {
        val svc = ControlService.instance ?: return
        val a = when (name) {
            "back" -> AccessibilityService.GLOBAL_ACTION_BACK
            "home" -> AccessibilityService.GLOBAL_ACTION_HOME
            "recents" -> AccessibilityService.GLOBAL_ACTION_RECENTS
            "notifications" -> AccessibilityService.GLOBAL_ACTION_NOTIFICATIONS
            "quick_settings" -> AccessibilityService.GLOBAL_ACTION_QUICK_SETTINGS
            "power_dialog" -> AccessibilityService.GLOBAL_ACTION_POWER_DIALOG
            "lock_screen" -> if (android.os.Build.VERSION.SDK_INT >= 28) AccessibilityService.GLOBAL_ACTION_LOCK_SCREEN else return
            "screenshot" -> if (android.os.Build.VERSION.SDK_INT >= 28) AccessibilityService.GLOBAL_ACTION_TAKE_SCREENSHOT else return
            else -> return
        }
        svc.performGlobalAction(a)
    }
}
'@

W 'mobile\android\app\src\main\java\com\remotecare\agent\ControlService.kt' @'
package com.remotecare.agent

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.graphics.Path
import android.graphics.Point
import android.graphics.PointF
import android.os.Build
import android.os.Bundle
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo

/**
 * Accessibility service used ONLY to inject taps/swipes/text requested by the console
 * during an active, user-approved screen-sharing session.  It must be enabled manually by
 * the device user (Settings > Accessibility > RemoteCare remote control).
 */
class ControlService : AccessibilityService() {
    companion object {
        @Volatile var instance: ControlService? = null
            private set
    }

    override fun onServiceConnected() {
        super.onServiceConnected()
        instance = this
    }

    override fun onUnbind(intent: android.content.Intent?): Boolean {
        instance = null
        return super.onUnbind(intent)
    }

    override fun onDestroy() {
        instance = null
        super.onDestroy()
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {}

    override fun onInterrupt() {}

    fun screenSize(): Point {
        val dm = ScreenCapture.realMetrics(this)
        return Point(dm.widthPixels, dm.heightPixels)
    }

    fun tap(p: PointF, durationMs: Long) {
        val path = Path()
        path.moveTo(p.x, p.y)
        dispatch(path, durationMs)
    }

    fun swipe(points: List<PointF>, durationMs: Long) {
        if (points.isEmpty()) return
        val path = Path()
        path.moveTo(points[0].x, points[0].y)
        for (i in 1 until points.size) path.lineTo(points[i].x, points[i].y)
        dispatch(path, durationMs)
    }

    private fun dispatch(path: Path, durationMs: Long) {
        val d = durationMs.coerceIn(1L, GestureDescription.getMaxGestureDuration())
        val g = GestureDescription.Builder()
            .addStroke(GestureDescription.StrokeDescription(path, 0, d))
            .build()
        dispatchGesture(g, null, null)
    }

    private fun focused(): AccessibilityNodeInfo? = findFocus(AccessibilityNodeInfo.FOCUS_INPUT)

    private fun currentText(node: AccessibilityNodeInfo): String {
        if (Build.VERSION.SDK_INT >= 26 && node.isShowingHintText) return ""
        return node.text?.toString() ?: ""
    }

    private fun setText(node: AccessibilityNodeInfo, text: String, cursor: Int) {
        val args = Bundle()
        args.putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, text)
        node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)
        val sel = Bundle()
        sel.putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_START_INT, cursor)
        sel.putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_END_INT, cursor)
        node.performAction(AccessibilityNodeInfo.ACTION_SET_SELECTION, sel)
    }

    /** Inserts text at the cursor of the focused input field. */
    fun typeText(t: String) {
        val node = focused() ?: return
        val cur = currentText(node)
        var start = node.textSelectionStart
        var end = node.textSelectionEnd
        if (start < 0 || end < 0 || start > cur.length || end > cur.length) {
            start = cur.length
            end = cur.length
        }
        val a = minOf(start, end)
        val b = maxOf(start, end)
        setText(node, cur.substring(0, a) + t + cur.substring(b), a + t.length)
    }

    fun backspace() {
        val node = focused() ?: return
        val cur = currentText(node)
        var start = node.textSelectionStart
        var end = node.textSelectionEnd
        if (start < 0 || end < 0 || start > cur.length || end > cur.length) {
            start = cur.length
            end = cur.length
        }
        val a = minOf(start, end)
        val b = maxOf(start, end)
        if (a == b) {
            if (a == 0) return
            setText(node, cur.substring(0, a - 1) + cur.substring(a), a - 1)
        } else {
            setText(node, cur.substring(0, a) + cur.substring(b), a)
        }
    }

    fun enter() {
        val node = focused() ?: return
        if (Build.VERSION.SDK_INT >= 30) {
            node.performAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_IME_ENTER.id)
        } else {
            typeText("\n")
        }
    }
}
'@

W 'mobile\android\app\src\main\java\com\remotecare\agent\AgentService.kt' @'
package com.remotecare.agent

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper

/**
 * Foreground service that keeps the console connection alive and owns screen capture.
 * The persistent notification makes it always visible to the user that the agent runs.
 */
class AgentService : Service() {
    companion object {
        const val ACTION_START = "com.remotecare.agent.START"
        const val ACTION_STOP = "com.remotecare.agent.STOP"
        const val ACTION_PROJECTION = "com.remotecare.agent.PROJECTION"
        const val ACTION_STOP_SCREEN = "com.remotecare.agent.STOP_SCREEN"
        const val EXTRA_CODE = "code"
        const val EXTRA_DATA = "data"
        private const val CHANNEL_STATUS = "status"
        private const val CHANNEL_ALERTS = "alerts"
        private const val ID_STATUS = 1
        private const val ID_ALERT = 2

        @Volatile var status: String = "Stopped"
            private set
        var statusListener: ((String) -> Unit)? = null

        fun start(ctx: Context) {
            val i = Intent(ctx, AgentService::class.java).setAction(ACTION_START)
            ctx.startForegroundService(i)
        }
    }

    private var connection: AgentConnection? = null
    private val main = Handler(Looper.getMainLooper())

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        val nm = getSystemService(NotificationManager::class.java)
        nm.createNotificationChannel(NotificationChannel(CHANNEL_STATUS, "Agent status", NotificationManager.IMPORTANCE_LOW))
        nm.createNotificationChannel(NotificationChannel(CHANNEL_ALERTS, "Support requests", NotificationManager.IMPORTANCE_HIGH))
        ScreenCapture.onStateChanged = { active ->
            if (!active) goForeground(false)
            setStatus(status)
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> {
                Prefs(this).enabled = false
                shutdown()
                stopSelf()
                return START_NOT_STICKY
            }
            ACTION_STOP_SCREEN -> ScreenCapture.stop()
            ACTION_PROJECTION -> {
                goForeground(true)    // must be in the foreground with type mediaProjection first
                val code = intent.getIntExtra(EXTRA_CODE, 0)
                val data = if (Build.VERSION.SDK_INT >= 33) intent.getParcelableExtra(EXTRA_DATA, Intent::class.java)
                           else @Suppress("DEPRECATION") intent.getParcelableExtra(EXTRA_DATA)
                if (data != null) ScreenCapture.start(this, code, data)
            }
            else -> goForeground(ScreenCapture.active)
        }
        if (connection == null) {
            Prefs(this).enabled = true
            connection = AgentConnection(this).also { it.start() }
        }
        return START_STICKY
    }

    private fun goForeground(projection: Boolean) {
        val n = statusNotification(status)
        if (Build.VERSION.SDK_INT >= 34) {
            var type = ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE
            if (projection) type = type or ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION
            startForeground(ID_STATUS, n, type)
        } else if (Build.VERSION.SDK_INT >= 29 && projection) {
            startForeground(ID_STATUS, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION)
        } else {
            startForeground(ID_STATUS, n)
        }
    }

    private fun statusNotification(text: String): Notification {
        val open = PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        val b = Notification.Builder(this, CHANNEL_STATUS)
            .setSmallIcon(R.drawable.ic_agent)
            .setContentTitle(if (ScreenCapture.active) "RemoteCare - screen is being shared" else "RemoteCare Agent")
            .setContentText(text)
            .setOngoing(true)
            .setContentIntent(open)
        if (ScreenCapture.active) {
            val stop = PendingIntent.getService(this, 1, Intent(this, AgentService::class.java).setAction(ACTION_STOP_SCREEN),
                PendingIntent.FLAG_IMMUTABLE)
            b.addAction(Notification.Action.Builder(null, "Stop sharing", stop).build())
        }
        return b.build()
    }

    fun setStatus(s: String) {
        status = s
        getSystemService(NotificationManager::class.java).notify(ID_STATUS, statusNotification(s))
        main.post { statusListener?.invoke(s) }
    }

    fun notifyUser(title: String, text: String) {
        val open = PendingIntent.getActivity(this, 2, Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        val n = Notification.Builder(this, CHANNEL_ALERTS)
            .setSmallIcon(R.drawable.ic_agent)
            .setContentTitle(title)
            .setContentText(text)
            .setStyle(Notification.BigTextStyle().bigText(text))
            .setAutoCancel(true)
            .setContentIntent(open)
            .build()
        getSystemService(NotificationManager::class.java).notify(ID_ALERT, n)
    }

    /** Asks the user (via a high-priority notification + the app) to approve screen sharing. */
    fun requestScreenCapture() {
        val i = Intent(this, MainActivity::class.java)
            .putExtra(MainActivity.EXTRA_REQUEST_PROJECTION, true)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        val pi = PendingIntent.getActivity(this, 3, i, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        val n = Notification.Builder(this, CHANNEL_ALERTS)
            .setSmallIcon(R.drawable.ic_agent)
            .setContentTitle("Support wants to see your screen")
            .setContentText("Tap to review and allow screen sharing.")
            .setAutoCancel(true)
            .setContentIntent(pi)
            .setFullScreenIntent(pi, false)
            .build()
        getSystemService(NotificationManager::class.java).notify(ID_ALERT, n)
        // If the app is in the foreground we can open the request directly.
        if (MainActivity.visible) main.post { startActivity(i) }
    }

    private fun shutdown() {
        connection?.stop()
        connection = null
        ScreenCapture.stop()
        setStatus("Stopped")
    }

    override fun onDestroy() {
        shutdown()
        super.onDestroy()
    }
}
'@

W 'mobile\android\app\src\main\java\com\remotecare\agent\MainActivity.kt' @'
package com.remotecare.agent

import android.Manifest
import android.app.Activity
import android.content.ClipboardManager
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Typeface
import android.media.projection.MediaProjectionManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.provider.Settings
import android.view.View
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import android.widget.Toast

/**
 * Simple, transparent UI: what is configured, what is allowed, and big buttons to
 * connect / disconnect / stop sharing.  Built in code to avoid any library dependency.
 */
class MainActivity : Activity() {
    companion object {
        const val EXTRA_REQUEST_PROJECTION = "request_projection"
        private const val REQ_PROJECTION = 1
        private const val REQ_NOTIF = 2
        @Volatile var visible = false
    }

    private lateinit var prefs: Prefs
    private lateinit var statusView: TextView
    private lateinit var configView: TextView
    private lateinit var codeEdit: EditText
    private lateinit var nameEdit: EditText
    private lateinit var btnConnect: Button
    private lateinit var btnShare: Button
    private lateinit var btnControl: Button
    private lateinit var btnFiles: Button

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        prefs = Prefs(this)
        val pad = (16 * resources.displayMetrics.density).toInt()
        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(pad, pad, pad, pad)
        }
        fun title(t: String) = TextView(this).apply {
            text = t
            textSize = 18f
            setTypeface(typeface, Typeface.BOLD)
            setPadding(0, pad, 0, pad / 4)
        }
        fun button(t: String, onClick: () -> Unit) = Button(this).apply {
            text = t
            setOnClickListener { onClick() }
        }

        root.addView(TextView(this).apply {
            text = getString(R.string.app_name)
            textSize = 24f
            setTypeface(typeface, Typeface.BOLD)
        })
        statusView = TextView(this).apply { textSize = 16f; setPadding(0, pad / 2, 0, pad / 2) }
        root.addView(statusView)
        btnConnect = button("Connect") { toggleConnection() }
        root.addView(btnConnect)

        root.addView(title("1. Enrollment"))
        configView = TextView(this)
        root.addView(configView)
        codeEdit = EditText(this).apply { hint = "Paste the enrollment code (RC1-...)"; minLines = 2 }
        root.addView(codeEdit)
        val row = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        row.addView(button("Paste") {
            val cm = getSystemService(ClipboardManager::class.java)
            codeEdit.setText(cm.primaryClip?.getItemAt(0)?.coerceToText(this@MainActivity) ?: "")
        })
        row.addView(button("Save code") { saveCode() })
        root.addView(row)
        nameEdit = EditText(this).apply { hint = "Device name shown to support"; setText(prefs.name) }
        root.addView(nameEdit)

        root.addView(title("2. Permissions (you stay in control)"))
        btnShare = button("Share my screen now") { requestProjection() }
        root.addView(btnShare)
        btnControl = button("Allow remote control (Accessibility)") {
            startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
            Toast.makeText(this, "Enable 'RemoteCare remote control'", Toast.LENGTH_LONG).show()
        }
        root.addView(btnControl)
        btnFiles = button("Allow access to all files") {
            if (Build.VERSION.SDK_INT >= 30) {
                startActivity(Intent(Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                    Uri.parse("package:$packageName")))
            }
        }
        root.addView(btnFiles)
        root.addView(button("Stop screen sharing") {
            startService(Intent(this, AgentService::class.java).setAction(AgentService.ACTION_STOP_SCREEN))
        })
        root.addView(TextView(this).apply {
            text = "\nWhat your support team can do while connected:\n" +
                "- See device information (model, Android version, storage, battery, network)\n" +
                "- Browse, upload and download files you allowed access to\n" +
                "- Run diagnostic commands inside this app's sandbox\n" +
                "- See your screen ONLY after you approve Android's screen-sharing dialog\n" +
                "- Tap and type ONLY if you enabled 'RemoteCare remote control'\n\n" +
                "A notification is always shown while the agent runs. Tap 'Disconnect' at any time."
            setPadding(0, pad, 0, 0)
        })
        setContentView(ScrollView(this).apply { addView(root) })

        if (Build.VERSION.SDK_INT >= 33 &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), REQ_NOTIF)
        }
        handleIntent(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handleIntent(intent)
    }

    private fun handleIntent(i: Intent?) {
        if (i?.getBooleanExtra(EXTRA_REQUEST_PROJECTION, false) == true) {
            i.removeExtra(EXTRA_REQUEST_PROJECTION)
            if (!ScreenCapture.active) requestProjection()
        }
    }

    override fun onResume() {
        super.onResume()
        visible = true
        AgentService.statusListener = { runOnUiThread { refresh() } }
        refresh()
    }

    override fun onPause() {
        visible = false
        AgentService.statusListener = null
        super.onPause()
    }

    private fun refresh() {
        statusView.text = "Status: ${AgentService.status}"
        val running = prefs.enabled && AgentService.status != "Stopped"
        btnConnect.text = if (running) "Disconnect" else "Connect"
        configView.text = if (prefs.isConfigured)
            "Console: ${prefs.server}\nGroup: ${prefs.group.ifEmpty { "-" }}\n" +
                "Asks before: ${prefs.consentFor.joinToString().ifEmpty { "nothing (unattended)" }}"
        else "Not enrolled yet."
        btnShare.text = if (ScreenCapture.active) "Screen sharing is ON" else "Share my screen now"
        btnControl.text = if (ControlService.instance != null) "Remote control: ENABLED (tap to change)"
                          else "Allow remote control (Accessibility)"
        btnFiles.visibility = if (Build.VERSION.SDK_INT >= 30 && !Environment.isExternalStorageManager()) View.VISIBLE else View.GONE
    }

    private fun saveCode() {
        try {
            val code = codeEdit.text.toString()
            if (code.isNotBlank()) prefs.applyEnrollmentCode(code)
            if (nameEdit.text.isNotBlank()) prefs.name = nameEdit.text.toString().trim()
            codeEdit.setText("")
            Toast.makeText(this, "Saved", Toast.LENGTH_SHORT).show()
            refresh()
        } catch (e: Exception) {
            Toast.makeText(this, "Invalid code: ${e.message}", Toast.LENGTH_LONG).show()
        }
    }

    private fun toggleConnection() {
        if (prefs.enabled && AgentService.status != "Stopped") {
            startService(Intent(this, AgentService::class.java).setAction(AgentService.ACTION_STOP))
        } else {
            if (!prefs.isConfigured) {
                Toast.makeText(this, "Paste and save the enrollment code first", Toast.LENGTH_LONG).show()
                return
            }
            AgentService.start(this)
        }
        statusView.postDelayed({ refresh() }, 500)
    }

    private fun requestProjection() {
        val mpm = getSystemService(MediaProjectionManager::class.java)
        @Suppress("DEPRECATION")
        startActivityForResult(mpm.createScreenCaptureIntent(), REQ_PROJECTION)
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        @Suppress("DEPRECATION")
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == REQ_PROJECTION && resultCode == RESULT_OK && data != null) {
            val i = Intent(this, AgentService::class.java)
                .setAction(AgentService.ACTION_PROJECTION)
                .putExtra(AgentService.EXTRA_CODE, resultCode)
                .putExtra(AgentService.EXTRA_DATA, data)
            startForegroundService(i)
            statusView.postDelayed({ refresh() }, 500)
        }
    }
}
'@

W 'mobile\android\app\src\main\java\com\remotecare\agent\BootReceiver.kt' @'
package com.remotecare.agent

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/** Restarts the agent after a reboot if the user had it enabled. */
class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action == Intent.ACTION_BOOT_COMPLETED) {
            val p = Prefs(context)
            if (p.enabled && p.isConfigured) AgentService.start(context)
        }
    }
}
'@

Write-Host "PART 4b of 6: Android agent - screen, control, service, UI - done" -ForegroundColor Green
