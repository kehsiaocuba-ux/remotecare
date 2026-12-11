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
