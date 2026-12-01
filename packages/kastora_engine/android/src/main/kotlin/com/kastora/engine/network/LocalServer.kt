package com.kastora.engine.network

import android.util.Base64
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.IOException
import java.io.OutputStream
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.security.MessageDigest
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.CopyOnWriteArraySet
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.SynchronousQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit

/**
 * HTTP, WebSocket and MJPEG on one port, bound to a single local address so that
 * nothing is reachable through cellular or any other interface.
 */
class LocalServer(
    private val bindAddress: InetAddress,
    private val asset: (String) -> ByteArray?,
    private val deviceName: String,
    private val hub: SignalingHub,
) {
    private var serverSocket: ServerSocket? = null
    private val clients = CopyOnWriteArraySet<Socket>()
    private val mjpegClients = CopyOnWriteArraySet<ArrayBlockingQueue<ByteArray>>()
    // Bounded so a misbehaving device on the network cannot exhaust the phone.
    private val workers = ThreadPoolExecutor(0, 24, 30, TimeUnit.SECONDS, SynchronousQueue())

    @Volatile
    private var running = false

    var port = 0
        private set

    val hasMjpegViewers: Boolean get() = mjpegClients.isNotEmpty()

    fun start(): Int {
        var lastError: IOException? = null
        for (candidate in PORTS) {
            val socket = ServerSocket()
            try {
                socket.reuseAddress = true
                socket.bind(InetSocketAddress(bindAddress, candidate))
                serverSocket = socket
                port = candidate
                running = true
                Thread({ acceptLoop(socket) }, "kastora-accept").start()
                return candidate
            } catch (e: IOException) {
                socket.close()
                lastError = e
            }
        }
        throw IOException("No free port between ${PORTS.first} and ${PORTS.last}", lastError)
    }

    fun stop() {
        running = false
        runCatching { serverSocket?.close() }
        endStreams()
        // Give queued "bye" messages a moment to leave before cutting the sockets.
        Thread.sleep(100)
        clients.forEach { runCatching { it.close() } }
        workers.shutdownNow()
    }

    /** Keeps only the newest frame for each viewer, so a slow TV never builds up delay. */
    fun publishFrame(jpeg: ByteArray) {
        mjpegClients.forEach { queue ->
            queue.clear()
            queue.offer(jpeg)
        }
    }

    fun endStreams() {
        mjpegClients.forEach { queue ->
            queue.clear()
            queue.offer(END_OF_STREAM)
        }
    }

    private fun acceptLoop(server: ServerSocket) {
        while (running) {
            val client = try {
                server.accept()
            } catch (e: IOException) {
                break
            }
            clients.add(client)
            try {
                workers.execute { serve(client) }
            } catch (e: RejectedExecutionException) {
                clients.remove(client)
                client.close()
            }
        }
    }

    private fun serve(socket: Socket) {
        try {
            socket.tcpNoDelay = true
            socket.soTimeout = 10_000
            val input = DataInputStream(BufferedInputStream(socket.getInputStream()))
            val output = socket.getOutputStream()
            val head = readHead(input) ?: return
            val lines = head.split("\r\n")
            val request = lines.first().split(" ")
            if (request.size < 3 || request[0] != "GET") {
                respond(output, "405 Method Not Allowed")
                return
            }
            val headers = lines.drop(1)
                .filter { ':' in it }
                .associate { it.substringBefore(':').trim().lowercase() to it.substringAfter(':').trim() }
            val path = request[1].substringBefore('?')
            val query = request[1].substringAfter('?', "")

            when (path) {
                "/" -> file(output, "index.html", "text/html; charset=utf-8")
                "/receiver.js" -> file(output, "receiver.js", "text/javascript; charset=utf-8")
                "/receiver.css" -> file(output, "receiver.css", "text/css; charset=utf-8")
                "/api/info" -> respond(
                    output, "200 OK", "application/json",
                    JSONObject().put("app", "Kastora").put("protocol", 1).put("name", deviceName)
                        .toString().toByteArray(),
                )
                "/stream.mjpg" -> {
                    val token = query.split('&').firstOrNull { it.startsWith("token=") }?.substringAfter('=')
                    if (hub.isValidToken(token)) stream(output) else respond(output, "403 Forbidden")
                }
                "/ws" -> webSocket(socket, input, output, headers)
                else -> respond(output, "404 Not Found")
            }
        } catch (e: IOException) {
            // The viewer went away. Nothing to recover.
        } finally {
            clients.remove(socket)
            runCatching { socket.close() }
        }
    }

    private fun readHead(input: DataInputStream): String? {
        val bytes = ByteArrayOutputStream()
        var matched = 0
        while (bytes.size() < MAX_HEAD) {
            val next = input.read()
            if (next < 0) return null
            bytes.write(next)
            matched = when {
                next == "\r\n\r\n"[matched].code -> matched + 1
                next == '\r'.code -> 1
                else -> 0
            }
            if (matched == 4) return bytes.toString("ISO-8859-1").trimEnd()
        }
        return null
    }

    private fun file(output: OutputStream, name: String, type: String) {
        val body = asset(name)
        if (body == null) respond(output, "404 Not Found") else respond(output, "200 OK", type, body)
    }

    private fun respond(
        output: OutputStream,
        status: String,
        type: String = "text/plain",
        body: ByteArray = ByteArray(0),
    ) {
        output.write(
            ("HTTP/1.1 $status\r\nContent-Type: $type\r\nContent-Length: ${body.size}\r\n" +
                "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n")
                .toByteArray(),
        )
        output.write(body)
        output.flush()
    }

    private fun stream(output: OutputStream) {
        val queue = ArrayBlockingQueue<ByteArray>(1)
        mjpegClients.add(queue)
        try {
            output.write(
                ("HTTP/1.1 200 OK\r\nContent-Type: multipart/x-mixed-replace; boundary=kastora\r\n" +
                    "Cache-Control: no-store\r\nConnection: close\r\n\r\n").toByteArray(),
            )
            output.flush()
            while (running) {
                val frame = queue.poll(1, TimeUnit.SECONDS) ?: continue
                if (frame === END_OF_STREAM) break
                output.write(
                    "--kastora\r\nContent-Type: image/jpeg\r\nContent-Length: ${frame.size}\r\n\r\n".toByteArray(),
                )
                output.write(frame)
                output.write("\r\n".toByteArray())
                output.flush()
            }
        } catch (e: InterruptedException) {
            Thread.currentThread().interrupt()
        } finally {
            mjpegClients.remove(queue)
        }
    }

    // ---------- WebSocket (RFC 6455) ----------

    private fun webSocket(
        socket: Socket,
        input: DataInputStream,
        output: OutputStream,
        headers: Map<String, String>,
    ) {
        val key = headers["sec-websocket-key"]
        val origin = headers["origin"]
        if (key == null || (origin != null && origin != "http://${headers["host"]}")) {
            respond(output, "403 Forbidden")
            return
        }
        val accept = Base64.encodeToString(
            MessageDigest.getInstance("SHA-1").digest((key + WS_GUID).toByteArray()),
            Base64.NO_WRAP,
        )
        output.write(
            ("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" +
                "Sec-WebSocket-Accept: $accept\r\n\r\n").toByteArray(),
        )
        output.flush()
        socket.soTimeout = 30_000 // the receiver pings every 2 s

        val connection = Connection(socket, output)
        val session = hub.open(connection, socket.inetAddress.hostAddress.orEmpty())
        try {
            readMessages(input, connection, session)
        } finally {
            session.closed()
            connection.close()
            connection.awaitClosed()
        }
    }

    private fun readMessages(input: DataInputStream, connection: Connection, session: SignalingHub.Session) {
        val message = ByteArrayOutputStream()
        while (running) {
            val first = input.readUnsignedByte()
            val second = input.readUnsignedByte()
            val final = first and 0x80 != 0
            val opcode = first and 0x0f
            var length = (second and 0x7f).toLong()
            if (length == 126L) length = input.readUnsignedShort().toLong()
            else if (length == 127L) length = input.readLong()
            // Client frames must be masked.
            if (second and 0x80 == 0 || length < 0 || length + message.size() > MAX_MESSAGE) return

            val mask = ByteArray(4).also(input::readFully)
            val payload = ByteArray(length.toInt()).also(input::readFully)
            for (i in payload.indices) payload[i] = (payload[i].toInt() xor mask[i % 4].toInt()).toByte()

            when (opcode) {
                OP_TEXT, OP_CONTINUATION -> {
                    message.write(payload)
                    if (final) {
                        session.message(message.toString("UTF-8"))
                        message.reset()
                    }
                }
                OP_PING -> connection.write(OP_PONG, payload)
                OP_CLOSE -> return
            }
        }
    }

    /** Serialises writes on one thread so signaling callers never block on the network. */
    private class Connection(private val socket: Socket, private val output: OutputStream) : ViewerSocket {
        private val writer = Executors.newSingleThreadExecutor()

        override fun send(message: JSONObject) = write(OP_TEXT, message.toString().toByteArray())

        fun write(opcode: Int, payload: ByteArray) {
            submit {
                val header = ByteArrayOutputStream()
                header.write(0x80 or opcode)
                when {
                    payload.size < 126 -> header.write(payload.size)
                    payload.size < 65536 -> {
                        header.write(126)
                        header.write(payload.size shr 8)
                        header.write(payload.size and 0xff)
                    }
                    else -> {
                        header.write(127)
                        for (shift in 56 downTo 0 step 8) header.write((payload.size.toLong() shr shift).toInt() and 0xff)
                    }
                }
                output.write(header.toByteArray())
                output.write(payload)
                output.flush()
            }
        }

        override fun close() {
            write(OP_CLOSE, ByteArray(0))
            submit { socket.close() }
            writer.shutdown()
        }

        fun awaitClosed() {
            writer.awaitTermination(1, TimeUnit.SECONDS)
        }

        private fun submit(task: () -> Unit) {
            try {
                writer.execute { runCatching(task).onFailure { runCatching { socket.close() } } }
            } catch (e: RejectedExecutionException) {
                // Already closing.
            }
        }
    }

    private companion object {
        val PORTS = 8080..8089
        val END_OF_STREAM = ByteArray(0)
        const val MAX_HEAD = 8 * 1024
        const val MAX_MESSAGE = 256 * 1024
        const val WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        const val OP_CONTINUATION = 0x0
        const val OP_TEXT = 0x1
        const val OP_CLOSE = 0x8
        const val OP_PING = 0x9
        const val OP_PONG = 0xA
    }
}
