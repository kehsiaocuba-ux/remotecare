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
