package org.minstrelplayer.minstrel

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.EventChannel

/** Reports the cost of the app's default route while audio preloading is enabled. */
internal class PreloadNetwork(context: Context) : EventChannel.StreamHandler {
    private val connectivity = context.getSystemService(ConnectivityManager::class.java)
    private val main = Handler(Looper.getMainLooper())
    private var callback: ConnectivityManager.NetworkCallback? = null

    override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
        val manager = connectivity ?: return events.success("offline")
        var last: String? = null
        fun publish() {
            val current = try {
                route(manager)
            } catch (_: SecurityException) {
                "offline"
            }
            if (current != last) {
                last = current
                events.success(current)
            }
        }

        val listener = object : ConnectivityManager.NetworkCallback() {
            // Re-read the default on the main thread. The route or subscription
            // can already have changed by the time a queued callback runs.
            private fun changed() {
                main.post { if (callback === this) publish() }
            }

            override fun onAvailable(network: Network) = changed()
            override fun onLost(network: Network) = changed()
            override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) = changed()
            override fun onBlockedStatusChanged(network: Network, blocked: Boolean) = changed()
        }
        try {
            manager.registerDefaultNetworkCallback(listener)
        } catch (_: RuntimeException) {
            // A denied or exhausted callback registration cannot track a handover.
            return events.success("offline")
        }
        callback = listener
        publish()
    }

    override fun onCancel(arguments: Any?) {
        val listener = callback ?: return
        callback = null
        connectivity?.unregisterNetworkCallback(listener)
    }

    private fun route(manager: ConnectivityManager): String {
        val network = manager.activeNetwork ?: return "offline"
        val caps = manager.getNetworkCapabilities(network) ?: return "offline"
        if (caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR)) return "cellular"
        if (!caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) &&
            !caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)
        ) return "offline"
        // A local media server can be reachable without validated internet access.
        return if (caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)) "wifi" else "cellular"
    }
}
