package com.kadaliao.kadaremote

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import com.kadaliao.kadaremote.core.DiscoveredDevice
import com.kadaliao.kadaremote.core.TailnetPeer
import com.kadaliao.kadaremote.core.Wire
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import java.net.Inet4Address

/** Finds computers on the same network and on the tailnet. Belongs to the main thread. */
class Discovery(context: Context, private val scope: CoroutineScope) {
    private val manager = context.getSystemService(NsdManager::class.java)
    private val _nearby = MutableStateFlow<List<DiscoveredDevice>>(emptyList())
    private val _tailnet = MutableStateFlow<List<DiscoveredDevice>>(emptyList())
    val nearby: StateFlow<List<DiscoveredDevice>> = _nearby.asStateFlow()
    val tailnet: StateFlow<List<DiscoveredDevice>> = _tailnet.asStateFlow()

    private var browser: Browser? = null

    fun start() {
        if (browser != null) return
        browser = Browser().also { manager.discoverServices(Wire.SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, it) }
    }

    fun stop() {
        val old = browser ?: return
        browser = null
        old.wanted.clear()
        try { manager.stopServiceDiscovery(old) } catch (_: IllegalArgumentException) {}  // It never got to start.
    }

    /** Checks which tailnet machines run KadaRemote. */
    suspend fun probe(peers: List<TailnetPeer>) { _tailnet.value = DiscoveredDevice.probe(peers) }

    private inner class Browser : NsdManager.DiscoveryListener {
        /** Android looks up one service at a time. */
        val wanted = ArrayDeque<NsdServiceInfo>()
        private var busy = false

        /** Calls come from a thread of Android's. */
        private fun onMain(change: () -> Unit) { scope.launch { if (browser === this@Browser) change() } }

        override fun onServiceFound(service: NsdServiceInfo) = onMain { wanted += service; next() }

        override fun onServiceLost(service: NsdServiceInfo) = onMain {
            wanted.removeAll { it.serviceName == service.serviceName }
            _nearby.update { all -> all.filter { it.name != service.serviceName } }
        }

        private fun next() {
            if (busy) return
            val service = wanted.removeFirstOrNull() ?: return
            busy = true
            fun done(found: DiscoveredDevice?) = onMain {
                busy = false
                if (found != null) _nearby.update { all -> all.filter { it.name != found.name } + found }
                next()
            }
            @Suppress("DEPRECATION")  // What replaces it needs Android 14.
            manager.resolveService(service, object : NsdManager.ResolveListener {
                override fun onResolveFailed(info: NsdServiceInfo, error: Int) = done(null)
                override fun onServiceResolved(info: NsdServiceInfo) {
                    // IPv4, so that it can be saved: link-local IPv6 addresses hold only for one interface.
                    val address = info.host as? Inet4Address
                    fun text(key: String) = info.attributes[key]?.decodeToString()
                    done(address?.let { DiscoveredDevice(info.serviceName, text("m").orEmpty(), listOf(it.hostAddress!!), info.port, text("f"), false) })
                }
            })
        }

        override fun onStartDiscoveryFailed(type: String, error: Int) = onMain { browser = null }
        override fun onStopDiscoveryFailed(type: String, error: Int) {}
        override fun onDiscoveryStarted(type: String) {}
        override fun onDiscoveryStopped(type: String) {}
    }
}
