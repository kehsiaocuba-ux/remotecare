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
