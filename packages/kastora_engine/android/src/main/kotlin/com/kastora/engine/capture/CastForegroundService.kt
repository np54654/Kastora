package com.kastora.engine.capture

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.hardware.display.DisplayManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.util.DisplayMetrics
import android.util.Log
import android.util.Size
import android.view.Display
import com.kastora.engine.CastConfig
import com.kastora.engine.CastState
import com.kastora.engine.CastStatus
import com.kastora.engine.network.Discovery
import com.kastora.engine.network.HubDelegate
import com.kastora.engine.network.LocalAddress
import com.kastora.engine.network.LocalServer
import com.kastora.engine.network.NetworkInterfaces
import com.kastora.engine.network.SignalingHub
import org.json.JSONObject

/**
 * Owns the whole casting session so it keeps running while the user is in other apps.
 *
 * Order matters on Android 14+:
 *   1. the user accepts the system capture prompt (done by the plugin),
 *   2. this service calls startForeground with the mediaProjection type,
 *   3. only then is the MediaProjection created, with a callback, and one VirtualDisplay.
 */
class CastForegroundService : Service() {

    private val main = Handler(Looper.getMainLooper())
    private var config: CastConfig? = null
    private var address: LocalAddress? = null
    private var server: LocalServer? = null
    private var hub: SignalingHub? = null
    private var streamer: WebRtcStreamer? = null
    private var discovery: Discovery? = null
    private var wakeLock: PowerManager.WakeLock? = null
    private var sharedContentSize: Size? = null
    private var captureSize = Size(1280, 720)
    private var failed = false

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action != ACTION_START || config != null) {
            if (intent?.action == ACTION_STOP) stopSelf()
            // A second start while casting is ignored.
            return START_NOT_STICKY
        }
        val map = intent.getSerializableExtra(EXTRA_CONFIG) as? HashMap<*, *>
        @Suppress("DEPRECATION")
        val projectionData = intent.getParcelableExtra<Intent>(EXTRA_PROJECTION_DATA)
        if (map == null || projectionData == null) {
            stopSelf()
            return START_NOT_STICKY
        }
        val cast = CastConfig.fromMap(map)
        config = cast
        try {
            enterForeground(cast, url = null)
            start(cast, projectionData)
        } catch (e: Exception) {
            Log.e(TAG, "Could not start casting", e)
            fail(e.message ?: "Could not start casting")
        }
        // The capture permission cannot be replayed, so a restart would be useless.
        return START_NOT_STICKY
    }

    private fun enterForeground(cast: CastConfig, url: String?) {
        var type = ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION
        val micGranted = checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED
        if (cast.mic && micGranted && Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            type = type or ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
        }
        startForeground(NOTIFICATION_ID, notification(url), type)
    }

    private fun start(cast: CastConfig, projectionData: Intent) {
        CastState.update { CastStatus(state = "starting", mode = cast.mode) }
        val local = NetworkInterfaces.find(this, cast.mode) ?: error(
            if (cast.mode == "hotspot") "No hotspot found. Turn on the mobile hotspot and try again."
            else "Not connected to Wi-Fi.",
        )
        address = local
        captureSize = scaledSize(cast.shortSide)

        val rtc = WebRtcStreamer(
            context = this,
            config = cast,
            projectionData = projectionData,
            localIp = local.ip,
            listener = object : WebRtcStreamer.Listener {
                override fun onSignal(message: JSONObject) {
                    hub?.sendToViewer(message)
                }

                override fun onJpegFrame(jpeg: ByteArray) {
                    server?.publishFrame(jpeg)
                }

                override fun wantsJpegFrames() = server?.hasMjpegViewers == true

                override fun onSharedContentResized(width: Int, height: Int) {
                    main.post {
                        sharedContentSize = Size(width, height)
                        applyCaptureSize()
                    }
                }

                override fun onProjectionStopped() {
                    // The user tapped the system "stop sharing" chip, or locked the screen.
                    main.post { stopSelf() }
                }

                override fun onFailure(reason: String) {
                    main.post { fail(reason) }
                }
            },
        )
        streamer = rtc

        val signaling = SignalingHub(
            pin = SignalingHub.generatePin(),
            settings = {
                JSONObject()
                    .put("width", captureSize.width)
                    .put("height", captureSize.height)
                    .put("fps", cast.fps)
                    .put("audio", cast.hasAudio)
            },
            delegate = object : HubDelegate {
                override fun viewerJoined(transport: String, name: String) {
                    if (transport == "webrtc") rtc.connectViewer() else rtc.disconnectViewer()
                    rtc.setViewerPresent(true)
                    CastState.update { it.copy(state = "streaming", viewer = name) }
                }

                override fun viewerAnswer(sdp: String) = rtc.setAnswer(sdp)

                override fun viewerCandidate(candidate: String, sdpMid: String, sdpMLineIndex: Int) =
                    rtc.addCandidate(candidate, sdpMid, sdpMLineIndex)

                override fun viewerStats(stats: JSONObject) {
                    CastState.update {
                        if (it.state != "streaming") return@update it
                        it.copy(
                            latencyMs = if (stats.isNull("latencyMs")) null else stats.optInt("latencyMs"),
                            width = stats.optInt("width"),
                            height = stats.optInt("height"),
                            fps = stats.optInt("fps"),
                        )
                    }
                }

                override fun viewerLeft() {
                    rtc.disconnectViewer()
                    rtc.setViewerPresent(false)
                    server?.endStreams()
                    CastState.update {
                        if (it.state != "streaming") return@update it
                        it.copy(
                            state = "waiting", viewer = null, latencyMs = null,
                            width = captureSize.width, height = captureSize.height, fps = cast.fps,
                        )
                    }
                }
            },
        )
        hub = signaling

        val http = LocalServer(
            bindAddress = local.address,
            asset = { name -> runCatching { assets.open(name).use { it.readBytes() } }.getOrNull() },
            deviceName = Build.MODEL,
            hub = signaling,
        )
        server = http
        val port = http.start()
        rtc.start(captureSize)

        discovery = Discovery(this).also { it.advertise(port) }
        wakeLock = getSystemService(PowerManager::class.java)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "kastora:cast")
            .apply { acquire(MAX_SESSION_MS) }
        getSystemService(DisplayManager::class.java).registerDisplayListener(displayListener, main)
        main.postDelayed(networkWatcher, NETWORK_CHECK_MS)

        val url = "http://${local.ip}:$port"
        getSystemService(NotificationManager::class.java).notify(NOTIFICATION_ID, notification(url))
        CastState.update {
            CastStatus(
                state = "waiting", mode = cast.mode, url = url, pin = signaling.pin,
                interfaceName = local.interfaceName,
                width = captureSize.width, height = captureSize.height, fps = cast.fps,
            )
        }
    }

    /** Fits the screen (or shared app window) inside the 16:9 box for the chosen quality. */
    @Suppress("DEPRECATION")
    private fun scaledSize(shortSide: Int): Size {
        val source = sharedContentSize ?: DisplayMetrics().let { metrics ->
            getSystemService(DisplayManager::class.java)
                .getDisplay(Display.DEFAULT_DISPLAY)
                .getRealMetrics(metrics)
            Size(metrics.widthPixels, metrics.heightPixels)
        }
        val long = maxOf(source.width, source.height).toFloat()
        val short = minOf(source.width, source.height).toFloat()
        val scale = minOf(1f, shortSide / short, shortSide * 16f / 9f / long)
        // Multiples of 8 keep hardware encoders happy.
        fun align(value: Int) = maxOf(16, (value * scale).toInt() / 8 * 8)
        return Size(align(source.width), align(source.height))
    }

    private fun applyCaptureSize() {
        val cast = config ?: return
        val next = scaledSize(cast.shortSide)
        if (next == captureSize) return
        captureSize = next
        streamer?.resize(next)
        CastState.update { it.copy(width = next.width, height = next.height) }
    }

    private val displayListener = object : DisplayManager.DisplayListener {
        override fun onDisplayChanged(displayId: Int) {
            if (displayId == Display.DEFAULT_DISPLAY) applyCaptureSize() // rotation
        }

        override fun onDisplayAdded(displayId: Int) = Unit
        override fun onDisplayRemoved(displayId: Int) = Unit
    }

    private val networkWatcher = object : Runnable {
        override fun run() {
            val cast = config ?: return
            if (NetworkInterfaces.find(this@CastForegroundService, cast.mode)?.ip != address?.ip) {
                fail("The network changed. Start casting again.")
                return
            }
            main.postDelayed(this, NETWORK_CHECK_MS)
        }
    }

    private fun fail(reason: String) {
        failed = true
        CastState.update { CastStatus(state = "error", mode = it.mode, message = reason) }
        stopSelf()
    }

    private fun notification(url: String?): Notification {
        val manager = getSystemService(NotificationManager::class.java)
        manager.createNotificationChannel(
            NotificationChannel(CHANNEL_ID, "Casting", NotificationManager.IMPORTANCE_LOW),
        )
        val stop = PendingIntent.getService(
            this, 0,
            Intent(this, CastForegroundService::class.java).setAction(ACTION_STOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        return Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_menu_share)
            .setContentTitle("Kastora is casting your screen")
            .setContentText(url ?: "Starting…")
            .setOngoing(true)
            .addAction(Notification.Action.Builder(null, "Stop casting", stop).build())
            .build()
    }

    override fun onDestroy() {
        main.removeCallbacks(networkWatcher)
        getSystemService(DisplayManager::class.java).unregisterDisplayListener(displayListener)
        discovery?.stopAdvertising()
        hub?.stop()
        server?.stop()
        streamer?.release()
        wakeLock?.let { if (it.isHeld) it.release() }
        server = null
        hub = null
        streamer = null
        config = null
        if (!failed) CastState.update { CastStatus() }
        super.onDestroy()
    }

    companion object {
        private const val TAG = "KastoraService"
        private const val ACTION_START = "com.kastora.engine.START"
        private const val ACTION_STOP = "com.kastora.engine.STOP"
        private const val EXTRA_CONFIG = "config"
        private const val EXTRA_PROJECTION_DATA = "projectionData"
        private const val CHANNEL_ID = "kastora_cast"
        private const val NOTIFICATION_ID = 41
        private const val NETWORK_CHECK_MS = 3000L
        private const val MAX_SESSION_MS = 6 * 60 * 60 * 1000L

        fun start(context: Context, config: CastConfig, projectionData: Intent) {
            context.startForegroundService(
                Intent(context, CastForegroundService::class.java)
                    .setAction(ACTION_START)
                    .putExtra(EXTRA_CONFIG, config.toMap())
                    .putExtra(EXTRA_PROJECTION_DATA, projectionData),
            )
        }

        fun stop(context: Context) {
            context.stopService(Intent(context, CastForegroundService::class.java))
        }
    }
}
