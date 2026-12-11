# ===== PART 4a of 6: Android agent - project + connection + files/shell/info =====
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

W 'mobile\android\settings.gradle.kts' @'
pluginManagement {
    repositories { google(); mavenCentral(); gradlePluginPortal() }
}
dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories { google(); mavenCentral() }
}
rootProject.name = "RemoteCareAgent"
include(":app")
'@

W 'mobile\android\build.gradle.kts' @'
plugins {
    id("com.android.application") version "8.5.2" apply false
    id("org.jetbrains.kotlin.android") version "2.0.21" apply false
}
'@

W 'mobile\android\gradle.properties' @'
org.gradle.jvmargs=-Xmx2048m
android.useAndroidX=false
kotlin.code.style=official
'@

W 'mobile\android\app\build.gradle.kts' @'
plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

android {
    namespace = "com.remotecare.agent"
    compileSdk = 34
    defaultConfig {
        applicationId = "com.remotecare.agent"
        minSdk = 26
        targetSdk = 34
        versionCode = 1
        versionName = "0.1.0"
    }
    buildTypes {
        release {
            isMinifyEnabled = false
        }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions { jvmTarget = "17" }
}
// No third-party dependencies: only the Android framework + Kotlin stdlib.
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

W 'mobile\android\app\src\main\res\values\strings.xml' @'
<?xml version="1.0" encoding="utf-8"?>
<resources>
    <string name="app_name">RemoteCare Agent</string>
    <string name="control_service_label">RemoteCare remote control</string>
    <string name="control_service_description">Lets your IT support team tap, swipe and type on this device during a remote support session that you started. The support team cannot use it unless the RemoteCare Agent is connected.</string>
</resources>
'@

W 'mobile\android\app\src\main\res\xml\accessibility_service_config.xml' @'
<?xml version="1.0" encoding="utf-8"?>
<accessibility-service xmlns:android="http://schemas.android.com/apk/res/android"
    android:description="@string/control_service_description"
    android:accessibilityEventTypes="typeWindowStateChanged"
    android:accessibilityFeedbackType="feedbackGeneric"
    android:accessibilityFlags="flagDefault|flagRetrieveInteractiveWindows|flagReportViewIds"
    android:canPerformGestures="true"
    android:canRetrieveWindowContent="true"
    android:notificationTimeout="100" />
'@

W 'mobile\android\app\src\main\res\drawable\ic_agent.xml' @'
<?xml version="1.0" encoding="utf-8"?>
<vector xmlns:android="http://schemas.android.com/apk/res/android"
    android:width="48dp" android:height="48dp"
    android:viewportWidth="24" android:viewportHeight="24">
    <path android:fillColor="#2E7D32"
        android:pathData="M4,4h16a2,2 0,0 1,2 2v10a2,2 0,0 1,-2 2h-6v2h3v2H7v-2h3v-2H4a2,2 0,0 1,-2 -2V6a2,2 0,0 1,2 -2z" />
    <path android:fillColor="#FFFFFF"
        android:pathData="M12,7a3,3 0,1 1,0 6a3,3 0,0 1,0 -6z" />
</vector>
'@

W 'mobile\android\app\src\main\java\com\remotecare\agent\Prefs.kt' @'
package com.remotecare.agent

import android.content.Context
import android.os.Build
import android.util.Base64
import org.json.JSONObject
import java.util.UUID

/** Persistent agent configuration (same fields as the desktop agent.json). */
class Prefs(context: Context) {
    private val sp = context.getSharedPreferences("remotecare", Context.MODE_PRIVATE)

    var server: String
        get() = sp.getString("server", "") ?: ""
        set(v) = sp.edit().putString("server", v).apply()
    var fingerprint: String
        get() = sp.getString("fingerprint", "") ?: ""
        set(v) = sp.edit().putString("fingerprint", v).apply()
    var secret: String
        get() = sp.getString("secret", "") ?: ""
        set(v) = sp.edit().putString("secret", v).apply()
    var group: String
        get() = sp.getString("group", "") ?: ""
        set(v) = sp.edit().putString("group", v).apply()
    var name: String
        get() = sp.getString("name", null) ?: "${Build.MANUFACTURER} ${Build.MODEL}"
        set(v) = sp.edit().putString("name", v).apply()
    /** Identity token issued by the console on first connection (see docs/SECURITY.md). */
    var token: String
        get() = sp.getString("token", "") ?: ""
        set(v) = sp.edit().putString("token", v).apply()
    var consentFor: Set<String>
        get() = sp.getStringSet("consent_for", setOf("view", "control")) ?: emptySet()
        set(v) = sp.edit().putStringSet("consent_for", v).apply()
    var enabled: Boolean
        get() = sp.getBoolean("enabled", false)
        set(v) = sp.edit().putBoolean("enabled", v).apply()

    val agentId: String
        get() {
            var id = sp.getString("agent_id", null)
            if (id == null) {
                id = UUID.randomUUID().toString()
                sp.edit().putString("agent_id", id).apply()
            }
            return id
        }

    val isConfigured: Boolean get() = server.isNotEmpty() && fingerprint.isNotEmpty() && secret.isNotEmpty()

    /** Applies an "RC1-..." enrollment code generated by the console. */
    fun applyEnrollmentCode(code: String) {
        val c = code.trim()
        require(c.startsWith("RC1-")) { "Not a RemoteCare enrollment code" }
        val raw = Base64.decode(c.substring(4), Base64.URL_SAFE or Base64.NO_PADDING or Base64.NO_WRAP)
        val j = JSONObject(String(raw, Charsets.UTF_8))
        val newServer = j.getString("s")
        if (newServer != server || j.getString("f") != fingerprint) token = ""  // different console
        server = newServer
        fingerprint = j.getString("f")
        secret = j.getString("k")
        group = j.optString("g", "")
        if (j.has("c")) {
            val arr = j.getJSONArray("c")
            consentFor = (0 until arr.length()).map { arr.getString(it) }.toSet()
        }
    }
}
'@

W 'mobile\android\app\src\main\java\com\remotecare\agent\Wire.kt' @'
package com.remotecare.agent

import org.json.JSONObject
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.IOException
import java.security.MessageDigest
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec
import javax.net.ssl.X509TrustManager

/**
 * RemoteCare wire protocol (see docs/PROTOCOL.md):
 *   u32 header_len | u32 payload_len | JSON header | payload     (big-endian)
 */
class Frame(val header: JSONObject, val payload: ByteArray)

object Wire {
    private const val MAX_HEADER = 4 * 1024 * 1024
    private const val MAX_PAYLOAD = 64 * 1024 * 1024

    fun read(input: DataInputStream): Frame {
        val hlen = input.readInt()
        val plen = input.readInt()
        if (hlen <= 0 || hlen > MAX_HEADER || plen < 0 || plen > MAX_PAYLOAD) {
            throw IOException("invalid frame sizes $hlen/$plen")
        }
        val h = ByteArray(hlen)
        input.readFully(h)
        val p = ByteArray(plen)
        if (plen > 0) input.readFully(p)
        return Frame(JSONObject(String(h, Charsets.UTF_8)), p)
    }

    fun write(out: DataOutputStream, header: JSONObject, payload: ByteArray = ByteArray(0)) {
        val h = header.toString().toByteArray(Charsets.UTF_8)
        synchronized(out) {
            out.writeInt(h.size)
            out.writeInt(payload.size)
            out.write(h)
            if (payload.isNotEmpty()) out.write(payload)
            out.flush()
        }
    }
}

object Crypto {
    fun hmacHex(key: String, nonce: String, agentId: String): String {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(key.toByteArray(Charsets.UTF_8), "HmacSHA256"))
        return mac.doFinal((nonce + agentId).toByteArray(Charsets.UTF_8)).joinToString("") { "%02x".format(it) }
    }

    fun fingerprint(der: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(der).joinToString(":") { "%02X".format(it) }

    fun normalize(fp: String): String {
        val hex = fp.uppercase().filter { it in "0123456789ABCDEF" }
        return hex.chunked(2).joinToString(":")
    }
}

/**
 * Accepts exactly one certificate: the console's, identified by its SHA-256 fingerprint
 * (delivered inside the enrollment code).  No CA is involved, so a network attacker cannot
 * impersonate the console even with a "valid" certificate.
 */
class PinningTrustManager(expectedFingerprint: String) : X509TrustManager {
    private val expected = Crypto.normalize(expectedFingerprint)

    override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) {
        val leaf = chain?.firstOrNull() ?: throw CertificateException("no certificate")
        val fp = Crypto.fingerprint(leaf.encoded)
        if (!MessageDigest.isEqual(fp.toByteArray(), expected.toByteArray())) {
            throw CertificateException("console certificate does not match the pinned fingerprint")
        }
    }

    override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) {
        throw CertificateException("not used")
    }

    override fun getAcceptedIssuers(): Array<X509Certificate> = arrayOf()
}
'@

W 'mobile\android\app\src\main\java\com\remotecare\agent\AgentConnection.kt' @'
package com.remotecare.agent

import android.os.Build
import android.util.Log
import org.json.JSONArray
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.IOException
import java.net.InetSocketAddress
import java.security.SecureRandom
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLSocket

typealias RequestHandler = (params: JSONObject, payload: ByteArray) -> Pair<JSONObject, ByteArray>
typealias NotificationHandler = (params: JSONObject, payload: ByteArray) -> Unit

class DeniedException(msg: String) : Exception(msg)

/**
 * One long-lived, auto-reconnecting connection to the RemoteCare console.
 * Mirrors remotecare/agent/core.py.
 */
class AgentConnection(private val service: AgentService) {
    companion object {
        const val TAG = "RemoteCare"
        const val VERSION = "0.1.0"
        const val PROTOCOL = 1
    }

    private val prefs = Prefs(service)
    @Volatile private var running = true
    @Volatile private var socket: SSLSocket? = null
    @Volatile private var out: DataOutputStream? = null
    private var workers: ExecutorService = Executors.newFixedThreadPool(4)
    private val handlers = HashMap<String, RequestHandler>()
    private val notifications = HashMap<String, NotificationHandler>()
    val capabilities = sortedSetOf<String>()

    val context get() = service
    val files = FilesHandler()
    val shells = ShellManager(this)
    val screen = ScreenSessions(this)
    private var thread: Thread? = null

    init {
        SystemInfo.register(this)
        files.register(this)
        shells.register(this)
        screen.register(this)
    }

    fun method(name: String, capability: String? = null, h: RequestHandler) {
        handlers[name] = h
        if (capability != null) capabilities.add(capability)
    }

    fun notification(name: String, h: NotificationHandler) {
        notifications[name] = h
    }

    fun start() {
        thread = Thread({ loop() }, "rc-connection").also { it.start() }
    }

    fun stop() {
        running = false
        closeSocket()
        thread?.interrupt()
        workers.shutdownNow()
    }

    private fun closeSocket() {
        try { socket?.close() } catch (_: Exception) { }
    }

    private fun loop() {
        var delay = 2000L
        while (running) {
            try {
                if (!prefs.isConfigured) {
                    service.setStatus("Not enrolled - paste the code from your support team")
                } else {
                    connectOnce()
                    delay = 2000L
                }
            } catch (e: Exception) {
                Log.w(TAG, "connection failed", e)
                service.setStatus("Disconnected: ${e.message ?: e.javaClass.simpleName}")
            } finally {
                out = null
                closeSocket()
                shells.closeAll()
                screen.stopAll()
            }
            if (!running) break
            try { Thread.sleep(delay) } catch (_: InterruptedException) { break }
            delay = minOf(delay * 2, 60_000L)
        }
    }

    private fun connectOnce() {
        val server = prefs.server
        val idx = server.lastIndexOf(':')
        val host = if (idx > 0) server.substring(0, idx).trim('[', ']') else server
        val port = if (idx > 0) server.substring(idx + 1).toInt() else 47900
        service.setStatus("Connecting to $host:$port ...")

        val ctx = SSLContext.getInstance("TLS")
        ctx.init(null, arrayOf(PinningTrustManager(prefs.fingerprint)), SecureRandom())
        val s = ctx.socketFactory.createSocket() as SSLSocket
        socket = s
        s.connect(InetSocketAddress(host, port), 15_000)
        s.soTimeout = 30_000
        s.startHandshake()          // PinningTrustManager throws here if the console is not ours
        val input = DataInputStream(BufferedInputStream(s.inputStream, 65536))
        val output = DataOutputStream(BufferedOutputStream(s.outputStream, 65536))

        val challenge = Wire.read(input).header
        if (challenge.optString("t") != "challenge") throw IOException("expected challenge")
        val nonce = challenge.getString("nonce")
        val agentId = prefs.agentId
        val hello = JSONObject()
            .put("t", "hello")
            .put("agent_id", agentId)
            .put("hmac", Crypto.hmacHex(prefs.secret, nonce, agentId))
            .put("info", info())
        val token = prefs.token
        if (token.isNotEmpty()) hello.put("token_proof", Crypto.hmacHex(token, nonce, agentId))
        Wire.write(output, hello)
        val welcome = Wire.read(input).header
        if (welcome.optString("t") != "welcome") {
            throw IOException("console rejected this device: ${welcome.optString("reason", "unknown")}")
        }
        if (welcome.optString("token").isNotEmpty()) prefs.token = welcome.getString("token")
        // The console pings every 20 s: 60 s of silence means a dead (half-open) connection,
        // the blocking read then throws SocketTimeoutException and we reconnect.
        s.soTimeout = 60_000
        s.keepAlive = true
        out = output
        if (workers.isShutdown) workers = Executors.newFixedThreadPool(4)
        service.setStatus("Connected to $host:$port")

        val status = Thread({ statusLoop(output) }, "rc-status")
        status.isDaemon = true
        status.start()
        try {
            while (running) {
                val f = Wire.read(input)
                when (f.header.optString("t")) {
                    "req" -> workers.execute { handleRequest(f) }
                    "ntf" -> {
                        val fn = notifications[f.header.optString("method")]
                        try {
                            fn?.invoke(f.header.optJSONObject("params") ?: JSONObject(), f.payload)
                        } catch (e: Exception) {
                            Log.d(TAG, "notification failed", e)
                        }
                    }
                    "ping" -> send(JSONObject().put("t", "pong"))
                }
            }
        } finally {
            status.interrupt()
        }
    }

    private fun handleRequest(f: Frame) {
        val id = f.header.opt("id")
        val method = f.header.optString("method")
        val resp = JSONObject().put("t", "res").put("id", id)
        var payload = ByteArray(0)
        try {
            val h = handlers[method] ?: throw IllegalArgumentException("unknown method '$method'")
            val (result, data) = h(f.header.optJSONObject("params") ?: JSONObject(), f.payload)
            resp.put("ok", true).put("result", result)
            payload = data
        } catch (e: DeniedException) {
            resp.put("ok", false).put("error", e.message).put("code", "denied")
        } catch (e: Throwable) {
            resp.put("ok", false).put("error", "${e.javaClass.simpleName}: ${e.message}")
        }
        try { send(resp, payload) } catch (_: IOException) { }
    }

    fun send(header: JSONObject, payload: ByteArray = ByteArray(0)) {
        val o = out ?: throw IOException("not connected")
        try {
            Wire.write(o, header, payload)
        } catch (e: IOException) {
            closeSocket()
            throw e
        }
    }

    fun sendEvent(event: String, data: JSONObject, payload: ByteArray = ByteArray(0)): Boolean {
        return try {
            send(JSONObject().put("t", "evt").put("event", event).put("data", data), payload)
            true
        } catch (e: IOException) {
            false
        }
    }

    private fun statusLoop(o: DataOutputStream) {
        try {
            while (running && out === o) {
                sendEvent("status", SystemInfo.quickStatus(service))
                Thread.sleep(5000)
            }
        } catch (_: InterruptedException) { }
    }

    fun requireConsent(feature: String) {
        if (feature !in prefs.consentFor) return
        // Files / shell consent: the user explicitly enrolled + connected this device;
        // screen consent is enforced by Android's own MediaProjection dialog (see ScreenSessions).
        if (feature == "shell" || feature == "files") {
            service.notifyUser("Remote ${feature} access", "Your support team is accessing this device ($feature).")
        }
    }

    private fun info(): JSONObject = JSONObject()
        .put("name", prefs.name)
        .put("group", prefs.group)
        .put("hostname", Build.MODEL)
        .put("os", "Android")
        .put("os_version", "Android ${Build.VERSION.RELEASE} (API ${Build.VERSION.SDK_INT})")
        .put("arch", Build.SUPPORTED_ABIS.firstOrNull() ?: "")
        .put("user", "")
        .put("agent_version", VERSION)
        .put("agent_platform", "android")
        .put("protocol", PROTOCOL)
        .put("capabilities", JSONArray(capabilities.toList()))
        .put("policy", JSONObject()
            .put("processes", false)
            .put("files", true)
            .put("shell", true)
            .put("view", true)
            .put("control", true)
            .put("consent_for", JSONArray(prefs.consentFor.toList())))
}
'@

W 'mobile\android\app\src\main\java\com\remotecare\agent\SystemInfo.kt' @'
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
'@

W 'mobile\android\app\src\main\java\com\remotecare\agent\FilesHandler.kt' @'
package com.remotecare.agent

import android.os.Build
import android.os.Environment
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileNotFoundException
import java.io.RandomAccessFile
import java.security.MessageDigest

/** fs.* methods - same semantics as remotecare/agent/handlers/files.py */
class FilesHandler {
    private val maxChunk = 4 * 1024 * 1024

    private fun noAccessHint(): String =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && !Environment.isExternalStorageManager())
            " (grant 'All files access' in the RemoteCare app for full access)" else ""

    private fun file(params: JSONObject, key: String = "path"): File {
        val p = params.optString(key)
        require(p.isNotEmpty()) { "empty path" }
        return File(p).absoluteFile
    }

    private fun mode(f: File): String =
        (if (f.isDirectory) "d" else "-") + (if (f.canRead()) "r" else "-") +
            (if (f.canWrite()) "w" else "-") + (if (f.canExecute()) "x" else "-")

    private fun entry(f: File): JSONObject = JSONObject()
        .put("name", f.name.ifEmpty { f.path })
        .put("dir", f.isDirectory)
        .put("size", if (f.isDirectory) 0 else f.length())
        .put("mtime", f.lastModified() / 1000.0)
        .put("mode", mode(f))
        .put("link", false)
        .put("hidden", f.name.startsWith("."))

    private fun ok(o: JSONObject = JSONObject(), data: ByteArray = ByteArray(0)) = Pair(o, data)

    fun register(conn: AgentConnection) {
        conn.method("fs.roots", "files") { _, _ ->
            conn.requireConsent("files")
            val ext = Environment.getExternalStorageDirectory()
            val roots = JSONArray()
                .put(JSONObject().put("path", ext.absolutePath).put("label", "Internal shared storage"))
                .put(JSONObject().put("path", conn.context.filesDir.absolutePath).put("label", "Agent app data"))
                .put(JSONObject().put("path", "/").put("label", "/ (read-only, limited)"))
            ok(JSONObject().put("roots", roots).put("home", ext.absolutePath).put("sep", "/"))
        }
        conn.method("fs.list") { p, _ ->
            val dir = file(p)
            val children = dir.listFiles() ?: throw FileNotFoundException("cannot list ${dir.path}${noAccessHint()}")
            val entries = children.sortedWith(compareBy({ !it.isDirectory }, { it.name.lowercase() }))
                .map { entry(it) }
            ok(JSONObject().put("path", dir.path).put("parent", dir.parent ?: dir.path).put("entries", JSONArray(entries)))
        }
        conn.method("fs.stat") { p, _ ->
            val f = file(p)
            if (!f.exists()) throw FileNotFoundException(f.path + noAccessHint())
            ok(entry(f))
        }
        conn.method("fs.read") { p, _ ->
            val f = file(p)
            val offset = p.optLong("offset", 0)
            val length = minOf(p.optInt("length", 512 * 1024), maxChunk)
            RandomAccessFile(f, "r").use { raf ->
                val size = raf.length()
                raf.seek(offset)
                val buf = ByteArray(maxOf(0, minOf(length.toLong(), size - offset).toInt()))
                raf.readFully(buf)
                ok(JSONObject().put("size", size).put("offset", offset).put("eof", offset + buf.size >= size), buf)
            }
        }
        conn.method("fs.write") { p, payload ->
            val f = file(p)
            val offset = p.optLong("offset", 0)
            if (p.optBoolean("truncate") && offset == 0L) {
                f.parentFile?.mkdirs()
                f.writeBytes(payload)
            } else {
                RandomAccessFile(f, "rw").use { raf ->
                    raf.seek(offset)
                    raf.write(payload)
                }
            }
            if (!p.isNull("mtime") && p.has("mtime")) f.setLastModified((p.getDouble("mtime") * 1000).toLong())
            ok(JSONObject().put("written", payload.size))
        }
        conn.method("fs.mkdir") { p, _ ->
            val f = file(p)
            if (!f.isDirectory && !f.mkdirs()) throw java.io.IOException("cannot create ${f.path}${noAccessHint()}")
            ok()
        }
        conn.method("fs.delete") { p, _ ->
            val f = file(p)
            val done = if (f.isDirectory && p.optBoolean("recursive")) f.deleteRecursively() else f.delete()
            if (!done) throw java.io.IOException("cannot delete ${f.path}${noAccessHint()}")
            ok()
        }
        conn.method("fs.rename") { p, _ ->
            val src = file(p, "src")
            val dst = file(p, "dst")
            if (!src.renameTo(dst)) throw java.io.IOException("cannot rename ${src.path}")
            ok()
        }
        conn.method("fs.walk") { p, _ ->
            val root = file(p)
            val files = JSONArray()
            val dirs = JSONArray()
            root.walkTopDown().drop(1).forEach { f ->
                val rel = f.relativeTo(root).path.replace(File.separatorChar, '/')
                if (f.isDirectory) dirs.put(rel) else files.put(JSONObject().put("rel", rel).put("size", f.length()))
            }
            ok(JSONObject().put("path", root.path).put("files", files).put("dirs", dirs))
        }
        conn.method("fs.hash") { p, _ ->
            val md = MessageDigest.getInstance("SHA-256")
            file(p).inputStream().use { s ->
                val buf = ByteArray(1 shl 20)
                while (true) {
                    val n = s.read(buf)
                    if (n < 0) break
                    md.update(buf, 0, n)
                }
            }
            ok(JSONObject().put("sha256", md.digest().joinToString("") { "%02x".format(it) }))
        }
    }
}
'@

W 'mobile\android\app\src\main\java\com\remotecare\agent\ShellManager.kt' @'
package com.remotecare.agent

import org.json.JSONObject
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

/**
 * Remote shell inside the app sandbox (/system/bin/sh).  Useful for diagnostics
 * (getprop, dumpsys-like info available to apps, ping, df, ls...).
 */
class ShellManager(private val conn: AgentConnection) {
    private class Shell(val id: String, val process: Process)

    private val shells = ConcurrentHashMap<String, Shell>()

    fun register(c: AgentConnection) {
        c.method("shell.open", "shell") { _, _ ->
            c.requireConsent("shell")
            val id = UUID.randomUUID().toString().replace("-", "").substring(0, 12)
            val pb = ProcessBuilder("/system/bin/sh", "-i").redirectErrorStream(true)
            pb.directory(c.context.filesDir)
            pb.environment()["HOME"] = c.context.filesDir.absolutePath
            val proc = pb.start()
            val sh = Shell(id, proc)
            shells[id] = sh
            Thread({ pump(sh) }, "rc-shell-$id").start()
            Pair(JSONObject().put("session", id).put("pid", -1).put("encoding", "utf-8"), ByteArray(0))
        }
        c.method("shell.close") { p, _ ->
            shells.remove(p.optString("session"))?.process?.destroy()
            Pair(JSONObject(), ByteArray(0))
        }
        c.notification("shell.input") { p, payload ->
            shells[p.optString("session")]?.process?.outputStream?.let {
                it.write(payload)
                it.flush()
            }
        }
        c.notification("shell.interrupt") { p, _ ->
            // no job control without a TTY: restart-free best effort is to send Ctrl+C byte
            shells[p.optString("session")]?.process?.outputStream?.let { it.write(3); it.flush() }
        }
        c.notification("shell.resize") { _, _ -> }
    }

    private fun pump(sh: Shell) {
        val buf = ByteArray(16384)
        val input = sh.process.inputStream
        try {
            while (true) {
                val n = input.read(buf)
                if (n < 0) break
                if (!conn.sendEvent("shell.output", JSONObject().put("session", sh.id), buf.copyOf(n))) break
            }
        } catch (_: Exception) { }
        val code = try { sh.process.waitFor() } catch (_: Exception) { -1 }
        shells.remove(sh.id)
        conn.sendEvent("shell.exit", JSONObject().put("session", sh.id).put("code", code))
    }

    fun closeAll() {
        for (s in shells.values) s.process.destroy()
        shells.clear()
    }
}
'@

Write-Host "PART 4a of 6: Android agent - project + connection + files/shell/info - done" -ForegroundColor Green
