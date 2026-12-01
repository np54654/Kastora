package com.kastora.engine.network

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.os.Handler
import android.os.Looper
import java.io.IOException
import java.net.DatagramPacket
import java.net.InetSocketAddress
import java.net.MulticastSocket
import java.net.NetworkInterface
import java.net.SocketTimeoutException

/** Advertises the phone and lists TVs seen through mDNS and SSDP. Informational only. */
class Discovery(context: Context) {
    private val app = context.applicationContext
    private val nsd = app.getSystemService(NsdManager::class.java)
    private val wifi = app.getSystemService(WifiManager::class.java)
    private val main = Handler(Looper.getMainLooper())
    private val found = LinkedHashMap<String, Map<String, String?>>()
    private val listeners = mutableListOf<NsdManager.DiscoveryListener>()
    private var registration: NsdManager.RegistrationListener? = null
    private var multicastLock: WifiManager.MulticastLock? = null
    private var ssdpSocket: MulticastSocket? = null
    private var onChange: ((List<Map<String, String?>>) -> Unit)? = null

    fun advertise(port: Int) {
        stopAdvertising()
        val info = NsdServiceInfo().apply {
            serviceName = "Kastora"
            serviceType = "_kastora._tcp."
            setPort(port)
        }
        val listener = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(serviceInfo: NsdServiceInfo) = Unit
            override fun onRegistrationFailed(serviceInfo: NsdServiceInfo, errorCode: Int) = Unit
            override fun onServiceUnregistered(serviceInfo: NsdServiceInfo) = Unit
            override fun onUnregistrationFailed(serviceInfo: NsdServiceInfo, errorCode: Int) = Unit
        }
        runCatching { nsd.registerService(info, NsdManager.PROTOCOL_DNS_SD, listener) }
            .onSuccess { registration = listener }
    }

    fun stopAdvertising() {
        registration?.let { runCatching { nsd.unregisterService(it) } }
        registration = null
    }

    fun start(local: LocalAddress?, listener: (List<Map<String, String?>>) -> Unit) {
        stop()
        onChange = listener
        multicastLock = wifi.createMulticastLock("kastora").apply {
            setReferenceCounted(false)
            acquire()
        }
        TYPES.forEach { (type, kind) -> browse(type, kind) }
        if (local != null) searchSsdp(local)
    }

    fun stop() {
        onChange = null
        listeners.forEach { runCatching { nsd.stopServiceDiscovery(it) } }
        listeners.clear()
        ssdpSocket?.close()
        ssdpSocket = null
        multicastLock?.let { if (it.isHeld) it.release() }
        multicastLock = null
        synchronized(found) { found.clear() }
    }

    private fun browse(type: String, kind: String) {
        val listener = object : NsdManager.DiscoveryListener {
            override fun onServiceFound(info: NsdServiceInfo) =
                put("$kind:${info.serviceName}", info.serviceName, kind, null)

            override fun onServiceLost(info: NsdServiceInfo) = remove("$kind:${info.serviceName}")
            override fun onDiscoveryStarted(serviceType: String) = Unit
            override fun onDiscoveryStopped(serviceType: String) = Unit
            override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) = Unit
            override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) = Unit
        }
        runCatching { nsd.discoverServices(type, NsdManager.PROTOCOL_DNS_SD, listener) }
            .onSuccess { listeners.add(listener) }
    }

    /** SSDP is sent from the chosen interface, so it also covers the hotspot subnet. */
    private fun searchSsdp(local: LocalAddress) {
        val socket = try {
            MulticastSocket(InetSocketAddress(local.address, 0)).apply {
                NetworkInterface.getByName(local.interfaceName)?.let { networkInterface = it }
                soTimeout = 2000
            }
        } catch (e: IOException) {
            return
        }
        ssdpSocket = socket
        Thread({
            val query = ("M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\n" +
                "MAN: \"ssdp:discover\"\r\nMX: 1\r\n" +
                "ST: urn:schemas-upnp-org:device:MediaRenderer:1\r\n\r\n").toByteArray()
            val target = InetSocketAddress("239.255.255.250", 1900)
            val buffer = ByteArray(2048)
            var round = 0
            while (!socket.isClosed) {
                try {
                    if (round++ % 4 == 0) socket.send(DatagramPacket(query, query.size, target))
                    val packet = DatagramPacket(buffer, buffer.size)
                    socket.receive(packet)
                    val reply = String(packet.data, 0, packet.length)
                    val server = reply.lineSequence()
                        .firstOrNull { it.startsWith("SERVER:", ignoreCase = true) }
                        ?.substringAfter(':')?.trim()
                    val address = packet.address.hostAddress
                    put("ssdp:$address", server?.take(60) ?: "Media renderer", "dlna", address)
                } catch (e: SocketTimeoutException) {
                    // Normal: loop and search again.
                } catch (e: IOException) {
                    break
                }
            }
        }, "kastora-ssdp").start()
    }

    private fun put(key: String, name: String, kind: String, address: String?) {
        synchronized(found) {
            val entry = mapOf("name" to name, "kind" to kind, "address" to address)
            if (found.put(key, entry) == entry) return
        }
        publish()
    }

    private fun remove(key: String) {
        synchronized(found) { found.remove(key) ?: return }
        publish()
    }

    private fun publish() {
        main.post {
            val snapshot = synchronized(found) { found.values.toList() }
            onChange?.invoke(snapshot)
        }
    }

    private companion object {
        val TYPES = listOf(
            "_kastora-rx._tcp." to "kastora",
            "_googlecast._tcp." to "cast",
            "_airplay._tcp." to "airplay",
        )
    }
}
