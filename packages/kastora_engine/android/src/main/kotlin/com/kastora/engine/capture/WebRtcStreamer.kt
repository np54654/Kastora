package com.kastora.engine.capture

import android.content.Context
import android.content.Intent
import android.media.MediaRecorder
import android.media.projection.MediaProjection
import android.os.Handler
import android.os.Looper
import android.util.Size
import com.kastora.engine.CastConfig
import org.json.JSONObject
import org.webrtc.AudioSource
import org.webrtc.AudioTrack
import org.webrtc.DataChannel
import org.webrtc.DefaultVideoDecoderFactory
import org.webrtc.DefaultVideoEncoderFactory
import org.webrtc.EglBase
import org.webrtc.IceCandidate
import org.webrtc.MediaConstraints
import org.webrtc.MediaStream
import org.webrtc.MediaStreamTrack
import org.webrtc.PeerConnection
import org.webrtc.PeerConnectionFactory
import org.webrtc.RtpParameters
import org.webrtc.RtpTransceiver
import org.webrtc.ScreenCapturerAndroid
import org.webrtc.SdpObserver
import org.webrtc.SessionDescription
import org.webrtc.SurfaceTextureHelper
import org.webrtc.VideoSource
import org.webrtc.VideoTrack
import org.webrtc.audio.AudioDeviceModule
import org.webrtc.audio.JavaAudioDeviceModule
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/**
 * Screen capture → hardware H.264 (MediaCodec, through libwebrtc) → one WebRTC viewer.
 * All peer connection work runs on a single thread.
 */
class WebRtcStreamer(
    context: Context,
    private val config: CastConfig,
    private val projectionData: Intent,
    private val localIp: String,
    private val listener: Listener,
) {
    interface Listener {
        fun onSignal(message: JSONObject)
        fun onJpegFrame(jpeg: ByteArray)
        fun wantsJpegFrames(): Boolean
        fun onSharedContentResized(width: Int, height: Int)
        fun onProjectionStopped()
        fun onFailure(reason: String)
    }

    private val app = context.applicationContext
    private val rtc = Executors.newSingleThreadScheduledExecutor()
    private val egl = EglBase.create()
    private val mixer = if (config.hasAudio) AudioMixer(config.internalAudio, config.mic) else null
    private val jpeg = MjpegEncoder(listener::wantsJpegFrames, listener::onJpegFrame)

    private var audioModule: AudioDeviceModule? = null
    private lateinit var factory: PeerConnectionFactory
    private var capturer: ScreenCapturerAndroid? = null
    private var textureHelper: SurfaceTextureHelper? = null
    private var videoSource: VideoSource? = null
    private var videoTrack: VideoTrack? = null
    private var audioSource: AudioSource? = null
    private var audioTrack: AudioTrack? = null
    private var peer: PeerConnection? = null
    private val pendingCandidates = mutableListOf<IceCandidate>()
    private var remoteReady = false

    @Volatile
    private var viewerPresent = false

    private val projectionCallback = object : MediaProjection.Callback() {
        override fun onStop() = listener.onProjectionStopped()

        // API 34+: the user may share a single app window instead of the whole screen.
        override fun onCapturedContentResize(width: Int, height: Int) =
            listener.onSharedContentResized(width, height)
    }

    /** Call on the main thread, after startForeground. Throws if capture cannot start. */
    fun start(size: Size) {
        check(Looper.myLooper() == Looper.getMainLooper())
        PeerConnectionFactory.initialize(
            PeerConnectionFactory.InitializationOptions.builder(app).createInitializationOptions(),
        )

        val builder = PeerConnectionFactory.builder()
            // The network monitor only reports ConnectivityManager networks, which leaves
            // out the hotspot interface. Without it ICE lists interfaces itself.
            .setOptions(PeerConnectionFactory.Options().apply { disableNetworkMonitor = true })
            .setVideoEncoderFactory(DefaultVideoEncoderFactory(egl.eglBaseContext, false, true))
            .setVideoDecoderFactory(DefaultVideoDecoderFactory(egl.eglBaseContext))

        if (mixer != null) {
            val module = JavaAudioDeviceModule.builder(app)
                .setAudioSource(MediaRecorder.AudioSource.MIC)
                .setSampleRate(48_000)
                .setUseStereoInput(config.internalAudio)
                // Echo and noise processing would damage music and game audio.
                .setUseHardwareAcousticEchoCanceler(false)
                .setUseHardwareNoiseSuppressor(false)
                .setAudioBufferCallback(mixer)
                .createAudioDeviceModule()
            audioModule = module
            builder.setAudioDeviceModule(module)
        }
        factory = builder.createPeerConnectionFactory()

        val screen = ScreenCapturerAndroid(projectionData, projectionCallback)
        val helper = SurfaceTextureHelper.create("kastora-capture", egl.eglBaseContext)
        val source = factory.createVideoSource(true)
        screen.initialize(helper, app, source.capturerObserver)
        screen.startCapture(size.width, size.height, config.fps) // creates the one VirtualDisplay
        source.adaptOutputFormat(size.width, size.height, config.fps) // enforces the frame rate
        capturer = screen
        textureHelper = helper
        videoSource = source
        videoTrack = factory.createVideoTrack("screen", source).also { it.addSink(jpeg) }

        if (mixer != null) {
            mixer.projection = screen.mediaProjection
            val constraints = MediaConstraints().apply {
                listOf("googEchoCancellation", "googAutoGainControl", "googNoiseSuppression", "googHighpassFilter")
                    .forEach { optional.add(MediaConstraints.KeyValuePair(it, "false")) }
            }
            audioSource = factory.createAudioSource(constraints)
            audioTrack = factory.createAudioTrack("audio", audioSource)
        }

        // A still screen produces no frames, which would leave a new viewer black.
        rtc.scheduleWithFixedDelay({ if (viewerPresent) helper.forceFrame() }, 1, 1, TimeUnit.SECONDS)
    }

    fun setViewerPresent(present: Boolean) {
        viewerPresent = present
    }

    /** Rotation or window resize. Android 12+ resizes the existing VirtualDisplay. */
    fun resize(size: Size) {
        capturer?.changeCaptureFormat(size.width, size.height, config.fps)
        videoSource?.adaptOutputFormat(size.width, size.height, config.fps)
    }

    fun connectViewer() = onRtc {
        closePeer()
        val screenTrack = videoTrack ?: return@onRtc
        val configuration = PeerConnection.RTCConfiguration(emptyList()).apply {
            sdpSemantics = PeerConnection.SdpSemantics.UNIFIED_PLAN
        }
        val connection = factory.createPeerConnection(configuration, PeerEvents())
        if (connection == null) {
            listener.onFailure("WebRTC could not create a connection.")
            return@onRtc
        }
        peer = connection

        val sendOnly = RtpTransceiver.RtpTransceiverInit(
            RtpTransceiver.RtpTransceiverDirection.SEND_ONLY, listOf("kastora"),
        )
        val video = connection.addTransceiver(screenTrack, sendOnly)
        preferH264(video)
        limitSender(video)
        audioTrack?.let { connection.addTransceiver(it, sendOnly) }
        connection.setBitrate(300_000, minOf(config.bitrateKbps, 4000) * 1000, config.bitrateKbps * 1000)

        connection.createOffer(
            observer(onCreated = { offer ->
                val tuned = SessionDescription(offer.type, stereoOpus(offer.description))
                connection.setLocalDescription(
                    observer(onSet = {
                        listener.onSignal(JSONObject().put("type", "offer").put("sdp", tuned.description))
                    }),
                    tuned,
                )
            }),
            MediaConstraints(),
        )
    }

    fun setAnswer(sdp: String) = onRtc {
        val connection = peer ?: return@onRtc
        connection.setRemoteDescription(
            observer(onSet = {
                onRtc {
                    if (peer !== connection) return@onRtc
                    remoteReady = true
                    pendingCandidates.forEach { connection.addIceCandidate(it) }
                    pendingCandidates.clear()
                }
            }),
            SessionDescription(SessionDescription.Type.ANSWER, sdp),
        )
    }

    fun addCandidate(candidate: String, sdpMid: String, sdpMLineIndex: Int) = onRtc {
        val ice = IceCandidate(sdpMid, sdpMLineIndex, candidate)
        val connection = peer
        if (connection != null && remoteReady) connection.addIceCandidate(ice) else pendingCandidates.add(ice)
    }

    fun disconnectViewer() = onRtc { closePeer() }

    fun release() {
        onRtc { closePeer() }
        rtc.shutdown()
        rtc.awaitTermination(2, TimeUnit.SECONDS)
        // The projection callback must not report our own stop.
        runCatching { capturer?.stopCapture() }
        capturer?.dispose()
        videoTrack?.removeSink(jpeg)
        videoTrack?.dispose()
        videoSource?.dispose()
        audioTrack?.dispose()
        audioSource?.dispose()
        textureHelper?.dispose()
        jpeg.release()
        if (::factory.isInitialized) factory.dispose()
        audioModule?.release()
        mixer?.release()
        egl.release()
    }

    private fun onRtc(task: () -> Unit) {
        if (!rtc.isShutdown) rtc.execute(task)
    }

    private fun closePeer() {
        peer?.dispose()
        peer = null
        pendingCandidates.clear()
        remoteReady = false
    }

    private fun preferH264(transceiver: RtpTransceiver) {
        val codecs = factory.getRtpSenderCapabilities(MediaStreamTrack.MediaType.MEDIA_TYPE_VIDEO).codecs
        // H.264 first; the rest stay as fallbacks for receivers or phones that need them.
        val ordered = codecs.sortedByDescending { it.name.equals("H264", ignoreCase = true) }
        transceiver.setCodecPreferences(ordered)
    }

    private fun limitSender(transceiver: RtpTransceiver) {
        val sender = transceiver.sender
        val parameters = sender.parameters
        parameters.degradationPreference = RtpParameters.DegradationPreference.BALANCED
        parameters.encodings.forEach {
            it.maxBitrateBps = config.bitrateKbps * 1000
            it.maxFramerate = config.fps
        }
        sender.parameters = parameters
    }

    private fun stereoOpus(sdp: String): String {
        if (!config.internalAudio) return sdp
        val payload = Regex("a=rtpmap:(\\d+) opus/48000").find(sdp)?.groupValues?.get(1) ?: return sdp
        return sdp.replace(Regex("a=fmtp:$payload [^\r\n]*")) {
            "${it.value};stereo=1;sprop-stereo=1;maxaveragebitrate=128000"
        }
    }

    private fun observer(
        onCreated: (SessionDescription) -> Unit = {},
        onSet: () -> Unit = {},
    ) = object : SdpObserver {
        override fun onCreateSuccess(description: SessionDescription) = onRtc { onCreated(description) }
        override fun onSetSuccess() = onSet()
        override fun onCreateFailure(error: String) = listener.onFailure("WebRTC offer failed: $error")
        override fun onSetFailure(error: String) = listener.onFailure("WebRTC negotiation failed: $error")
    }

    private inner class PeerEvents : PeerConnection.Observer {
        override fun onIceCandidate(candidate: IceCandidate) {
            // Offer only the address we serve on, never cellular or VPN addresses.
            if (candidate.sdp.split(" ").getOrNull(4) != localIp) return
            listener.onSignal(
                JSONObject()
                    .put("type", "candidate")
                    .put("candidate", candidate.sdp)
                    .put("sdpMid", candidate.sdpMid)
                    .put("sdpMLineIndex", candidate.sdpMLineIndex),
            )
        }

        override fun onSignalingChange(newState: PeerConnection.SignalingState) = Unit
        override fun onIceConnectionChange(newState: PeerConnection.IceConnectionState) = Unit
        override fun onIceConnectionReceivingChange(receiving: Boolean) = Unit
        override fun onIceGatheringChange(newState: PeerConnection.IceGatheringState) = Unit
        override fun onIceCandidatesRemoved(candidates: Array<out IceCandidate>) = Unit
        override fun onAddStream(stream: MediaStream) = Unit
        override fun onRemoveStream(stream: MediaStream) = Unit
        override fun onDataChannel(channel: DataChannel) = Unit
        override fun onRenegotiationNeeded() = Unit
    }
}
