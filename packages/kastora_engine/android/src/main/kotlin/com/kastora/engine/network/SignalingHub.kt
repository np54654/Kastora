package com.kastora.engine.network

import android.os.SystemClock
import org.json.JSONException
import org.json.JSONObject
import java.security.MessageDigest
import java.security.SecureRandom

interface ViewerSocket {
    fun send(message: JSONObject)
    fun close()
}

/** Called while the hub holds its lock: hand work to another thread and return. */
interface HubDelegate {
    fun viewerJoined(transport: String, name: String)
    fun viewerAnswer(sdp: String)
    fun viewerCandidate(candidate: String, sdpMid: String, sdpMLineIndex: Int)
    fun viewerStats(stats: JSONObject)
    fun viewerLeft()
}

/** PIN check, single-viewer rule and message routing. See docs/protocol.md. */
class SignalingHub(
    val pin: String,
    private val settings: () -> JSONObject,
    private val delegate: HubDelegate,
    private val clock: () -> Long = SystemClock::elapsedRealtime,
) {
    inner class Session(internal val socket: ViewerSocket, internal val address: String) {
        internal var token: String? = null

        fun message(text: String) = receive(this, text)

        fun closed() = drop(this)
    }

    private class Attempts(var count: Int = 0, var lockedUntil: Long = 0)

    private var viewer: Session? = null
    private var failures = 0
    private val attempts = HashMap<String, Attempts>()
    private val random = SecureRandom()

    fun open(socket: ViewerSocket, address: String) = Session(socket, address)

    @Synchronized
    fun sendToViewer(message: JSONObject) {
        viewer?.socket?.send(message)
    }

    @Synchronized
    fun isValidToken(token: String?): Boolean {
        val expected = viewer?.token ?: return false
        return token != null && sameText(expected, token)
    }

    @Synchronized
    fun stop() {
        val current = viewer ?: return
        drop(current)
        current.socket.send(JSONObject().put("type", "bye").put("reason", "stopped"))
        current.socket.close()
    }

    @Synchronized
    private fun receive(session: Session, text: String) {
        try {
            val message = JSONObject(text)
            if (session.token == null) {
                hello(session, message)
                return
            }
            if (viewer !== session) return
            when (message.optString("type")) {
                "ping" -> session.socket.send(JSONObject().put("type", "pong").put("t", message.opt("t")))
                "answer" -> delegate.viewerAnswer(message.getString("sdp"))
                "candidate" -> delegate.viewerCandidate(
                    message.getString("candidate"),
                    message.optString("sdpMid"),
                    message.optInt("sdpMLineIndex"),
                )
                "stats" -> delegate.viewerStats(message)
            }
        } catch (e: JSONException) {
            reject(session, "protocol")
        }
    }

    private fun hello(session: Session, message: JSONObject) {
        val transport = message.optString("transport")
        if (message.optString("type") != "hello" || (transport != "webrtc" && transport != "mjpeg")) {
            reject(session, "protocol")
            return
        }
        val record = attempts.getOrPut(session.address) { Attempts() }
        if (failures >= ATTEMPTS_PER_SESSION || record.lockedUntil > clock()) {
            reject(session, "locked")
            return
        }
        if (!sameText(pin, message.optString("pin"))) {
            failures += 1
            record.count += 1
            if (record.count >= ATTEMPTS_PER_ADDRESS) {
                record.count = 0
                record.lockedUntil = clock() + LOCK_MS
            }
            reject(session, "bad_pin")
            return
        }
        attempts.remove(session.address)

        val previous = viewer
        if (previous != null) {
            if (previous.address != session.address) {
                reject(session, "busy")
                return
            }
            drop(previous)
            previous.socket.send(JSONObject().put("type", "bye").put("reason", "replaced"))
            previous.socket.close()
        }

        val token = ByteArray(16).also(random::nextBytes).joinToString("") { "%02x".format(it) }
        session.token = token
        viewer = session
        session.socket.send(
            JSONObject()
                .put("type", "welcome")
                .put("token", token)
                .put("transport", transport)
                .put("settings", settings()),
        )
        delegate.viewerJoined(transport, message.optString("name", "Screen").take(40))
    }

    private fun reject(session: Session, code: String) {
        session.socket.send(JSONObject().put("type", "error").put("code", code))
        session.socket.close()
    }

    @Synchronized
    private fun drop(session: Session) {
        if (viewer !== session) return
        viewer = null
        delegate.viewerLeft()
    }

    private fun sameText(a: String, b: String) = MessageDigest.isEqual(a.toByteArray(), b.toByteArray())

    companion object {
        private const val ATTEMPTS_PER_ADDRESS = 5
        private const val ATTEMPTS_PER_SESSION = 20
        private const val LOCK_MS = 60_000L

        fun generatePin(): String = "%04d".format(SecureRandom().nextInt(10_000))
    }
}
