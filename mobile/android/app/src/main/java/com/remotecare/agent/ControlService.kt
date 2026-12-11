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
