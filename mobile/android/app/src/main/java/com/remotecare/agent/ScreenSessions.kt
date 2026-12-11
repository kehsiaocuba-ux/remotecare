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
