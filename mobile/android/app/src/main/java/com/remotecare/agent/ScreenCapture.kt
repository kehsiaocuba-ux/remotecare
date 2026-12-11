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
