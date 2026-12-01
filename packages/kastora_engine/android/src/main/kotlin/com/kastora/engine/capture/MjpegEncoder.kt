package com.kastora.engine.capture

import android.graphics.ImageFormat
import android.graphics.Rect
import android.graphics.YuvImage
import org.webrtc.VideoFrame
import org.webrtc.VideoSink
import java.io.ByteArrayOutputStream
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Fallback for TV browsers without WebRTC. Taps the same capture as WebRTC (Android 14
 * allows only one VirtualDisplay) and does nothing unless an MJPEG viewer is connected.
 */
class MjpegEncoder(
    private val wanted: () -> Boolean,
    private val publish: (ByteArray) -> Unit,
) : VideoSink {

    private val worker = Executors.newSingleThreadExecutor()
    private val busy = AtomicBoolean(false)
    private var lastFrameNs = 0L

    override fun onFrame(frame: VideoFrame) {
        if (!wanted() || worker.isShutdown) return
        val now = System.nanoTime()
        if (now - lastFrameNs < FRAME_INTERVAL_NS || !busy.compareAndSet(false, true)) return
        lastFrameNs = now
        frame.retain()
        worker.execute {
            try {
                encode(frame)?.let(publish)
            } finally {
                frame.release()
                busy.set(false)
            }
        }
    }

    fun release() {
        worker.shutdown()
        worker.awaitTermination(1, TimeUnit.SECONDS)
    }

    private fun encode(frame: VideoFrame): ByteArray? {
        val image = frame.buffer.toI420() ?: return null
        try {
            val width = image.width
            val height = image.height
            val chromaWidth = (width + 1) / 2
            val chromaHeight = (height + 1) / 2
            // NV21: full Y plane followed by interleaved V and U. WebRTC frames use video
            // range (black 16, white 235) but JPEG expects full range, so expand each value.
            val nv21 = ByteArray(width * height + 2 * chromaWidth * chromaHeight)
            val y = image.dataY
            for (row in 0 until height) {
                y.position(row * image.strideY)
                y.get(nv21, row * width, width)
            }
            for (i in 0 until width * height) nv21[i] = FULL_LUMA[nv21[i].toInt() and 0xff]
            val u = image.dataU
            val v = image.dataV
            var offset = width * height
            for (row in 0 until chromaHeight) {
                for (column in 0 until chromaWidth) {
                    nv21[offset++] = FULL_CHROMA[v.get(row * image.strideV + column).toInt() and 0xff]
                    nv21[offset++] = FULL_CHROMA[u.get(row * image.strideU + column).toInt() and 0xff]
                }
            }
            val output = ByteArrayOutputStream()
            val encoded = YuvImage(nv21, ImageFormat.NV21, width, height, intArrayOf(width, chromaWidth * 2))
                .compressToJpeg(Rect(0, 0, width, height), QUALITY, output)
            return if (encoded) output.toByteArray() else null
        } finally {
            image.release()
        }
    }

    private companion object {
        const val FRAME_INTERVAL_NS = 1_000_000_000L / 12
        const val QUALITY = 65

        // Lookup tables: video range to full range.
        val FULL_LUMA = ByteArray(256) { ((it - 16) * 255 / 219).coerceIn(0, 255).toByte() }
        val FULL_CHROMA = ByteArray(256) { (128 + (it - 128) * 255 / 224).coerceIn(0, 255).toByte() }
    }
}
