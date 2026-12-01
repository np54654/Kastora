package com.kastora.engine

import android.os.Handler
import android.os.Looper
import java.util.concurrent.CopyOnWriteArraySet

/** Settings chosen in the UI. */
data class CastConfig(
    val mode: String,
    val shortSide: Int,
    val fps: Int,
    val bitrateKbps: Int,
    val internalAudio: Boolean,
    val mic: Boolean,
) {
    val hasAudio: Boolean get() = internalAudio || mic

    fun toMap(): HashMap<String, Any> = hashMapOf(
        "mode" to mode,
        "shortSide" to shortSide,
        "fps" to fps,
        "bitrateKbps" to bitrateKbps,
        "internalAudio" to internalAudio,
        "mic" to mic,
    )

    companion object {
        fun fromMap(map: Map<*, *>) = CastConfig(
            mode = if (map["mode"] == "hotspot") "hotspot" else "wifi",
            shortSide = if ((map["shortSide"] as? Number)?.toInt() == 1080) 1080 else 720,
            fps = if ((map["fps"] as? Number)?.toInt() == 60) 60 else 30,
            bitrateKbps = ((map["bitrateKbps"] as? Number)?.toInt() ?: 6000).coerceIn(1000, 20000),
            internalAudio = map["internalAudio"] as? Boolean ?: true,
            mic = map["mic"] as? Boolean ?: false,
        )
    }
}

data class CastStatus(
    val state: String = "idle", // idle, starting, waiting, streaming, error
    val mode: String? = null,
    val url: String? = null,
    val pin: String? = null,
    val interfaceName: String? = null,
    val width: Int = 0,
    val height: Int = 0,
    val fps: Int = 0,
    val latencyMs: Int? = null,
    val viewer: String? = null,
    val message: String? = null,
) {
    fun toMap(): Map<String, Any?> = mapOf(
        "type" to "status",
        "state" to state,
        "mode" to mode,
        "url" to url,
        "pin" to pin,
        "interfaceName" to interfaceName,
        "width" to width,
        "height" to height,
        "fps" to fps,
        "latencyMs" to latencyMs,
        "viewer" to viewer,
        "message" to message,
    )
}

/** Process-wide status shared by the service (writer) and the plugin (reader). */
object CastState {
    private val main = Handler(Looper.getMainLooper())
    private val listeners = CopyOnWriteArraySet<(CastStatus) -> Unit>()

    @Volatile
    var current = CastStatus()
        private set

    @Synchronized
    fun update(change: (CastStatus) -> CastStatus) {
        val next = change(current)
        if (next == current) return
        current = next
        main.post { listeners.forEach { it(next) } }
    }

    fun addListener(listener: (CastStatus) -> Unit) = listeners.add(listener)

    fun removeListener(listener: (CastStatus) -> Unit) = listeners.remove(listener)
}
