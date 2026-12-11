package com.remotecare.agent

import android.app.ActivityManager
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.BatteryManager
import android.os.Build
import android.os.Environment
import android.os.StatFs
import android.os.SystemClock
import org.json.JSONArray
import org.json.JSONObject
import java.net.NetworkInterface

object SystemInfo {
    fun register(conn: AgentConnection) {
        conn.method("sys.info", "sysinfo") { _, _ -> Pair(full(conn.context), ByteArray(0)) }
        conn.method("agent.ping") { _, _ -> Pair(JSONObject().put("time", System.currentTimeMillis() / 1000.0), ByteArray(0)) }
    }

    private fun memory(ctx: Context): ActivityManager.MemoryInfo {
        val am = ctx.getSystemService(ActivityManager::class.java)
        val mi = ActivityManager.MemoryInfo()
        am.getMemoryInfo(mi)
        return mi
    }

    fun quickStatus(ctx: Context): JSONObject {
        val mi = memory(ctx)
        // Note: Android 8+ does not let apps read system-wide CPU usage, so "cpu" is omitted.
        return JSONObject()
            .put("mem", 100.0 * (mi.totalMem - mi.availMem) / mi.totalMem)
            .put("uptime", SystemClock.elapsedRealtime() / 1000)
            .put("users", JSONArray())
    }

    private fun disk(path: java.io.File, mount: String): JSONObject? = try {
        val st = StatFs(path.absolutePath)
        val total = st.totalBytes
        val free = st.availableBytes
        JSONObject().put("device", mount).put("mount", path.absolutePath).put("fstype", "")
            .put("total", total).put("used", total - free).put("free", free)
            .put("percent", if (total > 0) 100.0 * (total - free) / total else 0.0)
    } catch (e: Exception) { null }

    fun full(ctx: Context): JSONObject {
        val mi = memory(ctx)
        val disks = JSONArray()
        disk(Environment.getDataDirectory(), "internal")?.let { disks.put(it) }
        disk(Environment.getExternalStorageDirectory(), "shared storage")?.let { disks.put(it) }
        val nics = JSONArray()
        try {
            for (ni in NetworkInterface.getNetworkInterfaces()) {
                val addrs = JSONArray()
                for (a in ni.inetAddresses) addrs.put(a.hostAddress?.substringBefore('%') ?: "")
                if (addrs.length() == 0) continue
                val mac = try { ni.hardwareAddress?.joinToString(":") { "%02x".format(it) } ?: "" } catch (e: Exception) { "" }
                nics.put(JSONObject().put("name", ni.name).put("up", ni.isUp).put("addresses", addrs).put("mac", mac))
            }
        } catch (_: Exception) { }
        var battery: JSONObject? = null
        ctx.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))?.let { b ->
            val level = b.getIntExtra(BatteryManager.EXTRA_LEVEL, -1)
            val scale = b.getIntExtra(BatteryManager.EXTRA_SCALE, 100)
            val plugged = b.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) != 0
            if (level >= 0) battery = JSONObject().put("percent", 100.0 * level / scale).put("plugged", plugged)
        }
        val bootTime = (System.currentTimeMillis() - SystemClock.elapsedRealtime()) / 1000.0
        val cores = Runtime.getRuntime().availableProcessors()
        return JSONObject()
            .put("hostname", "${Build.MANUFACTURER} ${Build.MODEL}")
            .put("platform", "Android ${Build.VERSION.RELEASE} (API ${Build.VERSION.SDK_INT}), build ${Build.DISPLAY}")
            .put("system", "Android")
            .put("release", Build.VERSION.RELEASE)
            .put("version", "Security patch ${Build.VERSION.SECURITY_PATCH}")
            .put("machine", Build.SUPPORTED_ABIS.joinToString(", "))
            .put("processor", Build.HARDWARE)
            .put("cpu_logical", cores)
            .put("cpu_physical", cores)
            .put("cpu_freq_mhz", JSONObject.NULL)
            .put("cpu_percent", 0)
            .put("mem_total", mi.totalMem)
            .put("mem_used", mi.totalMem - mi.availMem)
            .put("mem_percent", 100.0 * (mi.totalMem - mi.availMem) / mi.totalMem)
            .put("swap_total", 0)
            .put("swap_used", 0)
            .put("boot_time", bootTime)
            .put("disks", disks)
            .put("network", nics)
            .put("users", JSONArray())
            .put("battery", battery ?: JSONObject.NULL)
            .put("python", "")
            .put("agent_version", AgentConnection.VERSION)
            .put("agent_pid", android.os.Process.myPid())
    }
}
