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
