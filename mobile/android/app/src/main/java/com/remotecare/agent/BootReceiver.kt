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
