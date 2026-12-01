package com.kastora.engine.capture

import android.annotation.SuppressLint
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioPlaybackCaptureConfiguration
import android.media.AudioRecord
import android.media.projection.MediaProjection
import android.util.Log
import org.webrtc.audio.JavaAudioDeviceModule
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * WebRTC records the microphone. This rewrites each buffer in place: it removes the mic
 * if the user turned it off and mixes in the audio other apps are playing.
 *
 * Apps can opt out of playback capture, and calls are never captured.
 */
class AudioMixer(
    private val internalAudio: Boolean,
    private val mic: Boolean,
) : JavaAudioDeviceModule.AudioBufferCallback {

    @Volatile
    var projection: MediaProjection? = null

    private var playback: AudioRecord? = null
    private var scratch = ByteBuffer.allocateDirect(0)
    private var unavailable = false
    private var released = false

    @Synchronized
    override fun onBuffer(
        buffer: ByteBuffer,
        audioFormat: Int,
        channelCount: Int,
        sampleRate: Int,
        bytesRead: Int,
        captureTimeNs: Long,
    ): Long {
        if (audioFormat != AudioFormat.ENCODING_PCM_16BIT) return captureTimeNs
        val output = buffer.duplicate().order(ByteOrder.nativeOrder())
        output.clear()
        val size = output.capacity()

        if (!mic) {
            for (i in 0 until size - 1 step 2) output.putShort(i, 0)
        }

        val record = if (internalAudio) playbackRecord(channelCount, sampleRate, size) else null
        if (record != null) {
            if (scratch.capacity() < size) scratch = ByteBuffer.allocateDirect(size).order(ByteOrder.nativeOrder())
            scratch.clear()
            // Non-blocking: the microphone read already paces this thread.
            val read = record.read(scratch, size, AudioRecord.READ_NON_BLOCKING)
            for (i in 0 until read - 1 step 2) {
                val mixed = output.getShort(i) + scratch.getShort(i)
                output.putShort(i, mixed.coerceIn(Short.MIN_VALUE.toInt(), Short.MAX_VALUE.toInt()).toShort())
            }
        }
        return captureTimeNs
    }

    @SuppressLint("MissingPermission") // RECORD_AUDIO is checked before audio is enabled.
    private fun playbackRecord(channels: Int, sampleRate: Int, chunk: Int): AudioRecord? {
        playback?.let { return it }
        val source = projection ?: return null
        if (unavailable || released) return null
        return try {
            val capture = AudioPlaybackCaptureConfiguration.Builder(source)
                .addMatchingUsage(AudioAttributes.USAGE_MEDIA)
                .addMatchingUsage(AudioAttributes.USAGE_GAME)
                .addMatchingUsage(AudioAttributes.USAGE_UNKNOWN)
                .build()
            val mask = if (channels == 2) AudioFormat.CHANNEL_IN_STEREO else AudioFormat.CHANNEL_IN_MONO
            val minimum = AudioRecord.getMinBufferSize(sampleRate, mask, AudioFormat.ENCODING_PCM_16BIT)
            AudioRecord.Builder()
                .setAudioFormat(
                    AudioFormat.Builder()
                        .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                        .setSampleRate(sampleRate)
                        .setChannelMask(mask)
                        .build(),
                )
                .setBufferSizeInBytes(maxOf(minimum * 2, chunk * 4))
                .setAudioPlaybackCaptureConfig(capture)
                .build()
                .also {
                    it.startRecording()
                    playback = it
                }
        } catch (e: Exception) {
            Log.w("KastoraAudio", "Internal audio capture is unavailable", e)
            unavailable = true
            null
        }
    }

    @Synchronized
    fun release() {
        released = true
        playback?.runCatching {
            stop()
            release()
        }
        playback = null
    }
}
