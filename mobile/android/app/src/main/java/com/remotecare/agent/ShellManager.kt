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
