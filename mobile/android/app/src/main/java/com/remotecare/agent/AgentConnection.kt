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
