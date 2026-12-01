package com.kastora.engine.network

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import java.net.Inet4Address
import java.net.NetworkInterface

data class LocalAddress(val address: Inet4Address, val interfaceName: String) {
    val ip: String get() = address.hostAddress.orEmpty()
}

/**
 * Finds the IPv4 address to serve from. Addresses are always read from the device:
 * hotspot subnets differ between vendors and Android versions.
 */
object NetworkInterfaces {

    fun find(context: Context, mode: String): LocalAddress? =
        if (mode == "hotspot") hotspot(context) else lan(context)

    /** The Wi-Fi (preferred) or Ethernet network this phone has joined. */
    private fun lan(context: Context): LocalAddress? {
        val manager = context.getSystemService(ConnectivityManager::class.java)
        @Suppress("DEPRECATION")
        val networks = manager.allNetworks
        for (transport in intArrayOf(NetworkCapabilities.TRANSPORT_WIFI, NetworkCapabilities.TRANSPORT_ETHERNET)) {
            for (network in networks) {
                val capabilities = manager.getNetworkCapabilities(network) ?: continue
                if (!capabilities.hasTransport(transport)) continue
                if (capabilities.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) continue
                val properties = manager.getLinkProperties(network) ?: continue
                val name = properties.interfaceName ?: continue
                val address = properties.linkAddresses
                    .map { it.address }
                    .filterIsInstance<Inet4Address>()
                    .firstOrNull { !it.isLoopbackAddress }
                if (address != null) return LocalAddress(address, name)
            }
        }
        return null
    }

    /**
     * The interface the phone's own hotspot runs on. It is not a ConnectivityManager
     * network, so anything that is one (joined Wi-Fi, cellular, VPN) is ruled out first.
     */
    private fun hotspot(context: Context): LocalAddress? {
        val manager = context.getSystemService(ConnectivityManager::class.java)
        @Suppress("DEPRECATION")
        val joined = manager.allNetworks
            .mapNotNull { manager.getLinkProperties(it)?.interfaceName }
            .toSet()

        val interfaces = runCatching { NetworkInterface.getNetworkInterfaces()?.toList() }
            .getOrNull() ?: return null

        return interfaces
            .filter { runCatching { it.isUp && !it.isLoopback && !it.isPointToPoint }.getOrDefault(false) }
            .filter { it.name !in joined }
            .mapNotNull { candidate ->
                val rank = hotspotRank(candidate.name) ?: return@mapNotNull null
                val address = candidate.inetAddresses.toList()
                    .filterIsInstance<Inet4Address>()
                    .firstOrNull { it.isSiteLocalAddress }
                    ?: return@mapNotNull null
                rank to LocalAddress(address, candidate.name)
            }
            .minByOrNull { it.first }
            ?.second
    }

    /** Lower is more likely to be the hotspot. null means never use this interface. */
    fun hotspotRank(name: String): Int? = when {
        name.startsWith("ap") || name.startsWith("softap") || name.startsWith("swlan") -> 0
        name.startsWith("wlan") && name != "wlan0" -> 1
        // Some phones reuse wlan0 for the hotspot while Wi-Fi client mode is off.
        name == "wlan0" -> 2
        name.startsWith("br") -> 3
        else -> null
    }
}
