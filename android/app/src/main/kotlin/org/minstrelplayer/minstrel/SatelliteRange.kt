package org.minstrelplayer.minstrel

import java.io.File
import java.net.HttpURLConnection
import java.net.URI
import java.net.URL
import java.net.URLConnection
import java.security.cert.Certificate
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import java.util.concurrent.atomic.AtomicReference
import javax.net.ssl.HttpsURLConnection
import javax.net.ssl.SSLContext
import javax.net.ssl.X509TrustManager

/** One pinned HTTPS request. Only Dart can adopt these bytes into a partial track. */
internal class SatelliteRange(val file: File) {
    private val active = AtomicReference<HttpsURLConnection?>()
    @Volatile private var cancelled = false

    fun cancel() {
        cancelled = true
        val request = active.getAndSet(null) ?: return
        // Closing a socket can block while another thread is reading it.
        Thread { request.disconnect() }.start()
    }

    fun fetch(
        url: String,
        headers: Map<String, String>,
        certificate: ByteArray,
        length: Long,
        open: (URL) -> URLConnection? = { it.openConnection() },
    ): Map<String, String>? {
        var incomplete = false
        try {
            val endpoint = URI(url).toURL()
            if (cancelled || length <= 0 || endpoint.protocol != "https" || endpoint.userInfo != null) return null
            val request = open(endpoint) as? HttpsURLConnection ?: return null
            request.pin(certificate)
            request.instanceFollowRedirects = false
            request.useCaches = false
            request.connectTimeout = 5_000
            request.readTimeout = 25_000
            for ((name, value) in headers) request.setRequestProperty(name, value)
            active.set(request)
            if (cancelled || request.responseCode != HttpURLConnection.HTTP_PARTIAL) return null
            val response = buildMap {
                for ((name, values) in request.headerFields) {
                    if (name != null) put(name.lowercase(), values.joinToString(","))
                }
            }
            if (response["content-length"]?.let { it.toLongOrNull() != length } == true) return null
            if (cancelled || !file.createNewFile()) return null
            incomplete = true
            request.inputStream.use { input ->
                file.outputStream().use { output ->
                    val buffer = ByteArray(64 * 1024)
                    var remaining = length
                    while (!cancelled) {
                        val count = input.read(buffer)
                        if (count < 0) break
                        if (count > remaining) return null
                        output.write(buffer, 0, count)
                        remaining -= count
                    }
                    if (remaining != 0L) return null
                }
            }
            if (cancelled) return null
            incomplete = false
            return response
        } catch (_: Exception) {
            return null
        } finally {
            if (incomplete) file.delete()
            active.getAndSet(null)?.disconnect()
        }
    }

    // The satellite may have no DNS name. Dart already matched its public key
    // against the pairing. Require that exact leaf in TLS before sending HTTP.
    private fun HttpsURLConnection.pin(leaf: ByteArray) {
        fun matches(chain: Array<out Certificate>) = leaf.contentEquals(chain.firstOrNull()?.encoded)
        val trust = object : X509TrustManager {
            override fun checkServerTrusted(chain: Array<X509Certificate>, authType: String) {
                if (!matches(chain)) throw CertificateException()
            }

            override fun checkClientTrusted(chain: Array<X509Certificate>, authType: String) {
                throw CertificateException()
            }

            override fun getAcceptedIssuers() = emptyArray<X509Certificate>()
        }
        sslSocketFactory = SSLContext.getInstance("TLS").apply {
            init(null, arrayOf(trust), null)
        }.socketFactory
        setHostnameVerifier { _, session -> matches(session.peerCertificates) }
    }
}
