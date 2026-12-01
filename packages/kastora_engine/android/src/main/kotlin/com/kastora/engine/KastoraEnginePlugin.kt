package com.kastora.engine

import android.Manifest
import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.provider.Settings
import com.kastora.engine.capture.CastForegroundService
import com.kastora.engine.display.ExternalDisplays
import com.kastora.engine.network.Discovery
import com.kastora.engine.network.NetworkInterfaces
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry

class KastoraEnginePlugin :
    FlutterPlugin,
    ActivityAware,
    MethodChannel.MethodCallHandler,
    EventChannel.StreamHandler,
    PluginRegistry.ActivityResultListener,
    PluginRegistry.RequestPermissionsResultListener {

    private lateinit var context: Context
    private lateinit var methods: MethodChannel
    private lateinit var events: EventChannel
    private lateinit var displays: ExternalDisplays
    private lateinit var discovery: Discovery
    private var binding: ActivityPluginBinding? = null
    private var sink: EventChannel.EventSink? = null

    // A start request waiting on permission or capture prompts.
    private var pending: Pair<CastConfig, MethodChannel.Result>? = null

    private val statusListener: (CastStatus) -> Unit = { sink?.success(it.toMap()) }

    override fun onAttachedToEngine(flutter: FlutterPlugin.FlutterPluginBinding) {
        context = flutter.applicationContext
        methods = MethodChannel(flutter.binaryMessenger, "kastora/engine")
        events = EventChannel(flutter.binaryMessenger, "kastora/events")
        methods.setMethodCallHandler(this)
        events.setStreamHandler(this)
        displays = ExternalDisplays(context) { sink?.success(displays.report()) }
        displays.start()
        discovery = Discovery(context)
    }

    override fun onDetachedFromEngine(flutter: FlutterPlugin.FlutterPluginBinding) {
        displays.stop()
        discovery.stop()
        CastState.removeListener(statusListener)
        methods.setMethodCallHandler(null)
        events.setStreamHandler(null)
    }

    override fun onListen(arguments: Any?, eventSink: EventChannel.EventSink) {
        sink = eventSink
        CastState.addListener(statusListener)
        eventSink.success(CastState.current.toMap())
        eventSink.success(displays.report())
    }

    override fun onCancel(arguments: Any?) {
        CastState.removeListener(statusListener)
        sink = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "getNetwork" -> {
                val local = NetworkInterfaces.find(context, call.argument<String>("mode") ?: "wifi")
                result.success(local?.let { mapOf("ip" to it.ip, "interfaceName" to it.interfaceName) })
            }
            "startCast" -> startCast(CastConfig.fromMap(call.arguments as Map<*, *>), result)
            "stopCast" -> {
                CastForegroundService.stop(context)
                result.success(null)
            }
            "openHotspotSettings" -> {
                openHotspotSettings()
                result.success(null)
            }
            "getDisplayReport" -> result.success(displays.report())
            "showTestCard" -> {
                val activity = binding?.activity
                val show = call.argument<Boolean>("show") == true
                result.success(
                    if (show && activity != null) {
                        displays.showTestCard(activity)
                    } else {
                        displays.hideTestCard()
                        false
                    },
                )
            }
            "startDiscovery" -> {
                val local = NetworkInterfaces.find(context, call.argument<String>("mode") ?: "wifi")
                discovery.start(local) { found -> sink?.success(mapOf("type" to "devices", "devices" to found)) }
                result.success(null)
            }
            "stopDiscovery" -> {
                discovery.stop()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    // ---------- start flow: permissions → capture prompt → foreground service ----------

    private fun startCast(config: CastConfig, result: MethodChannel.Result) {
        val activity = binding?.activity
        if (activity == null) {
            result.error("no_activity", "Open the app to start casting.", null)
            return
        }
        if (pending != null) {
            result.error("busy", "A start request is already in progress.", null)
            return
        }
        pending = config to result

        val wanted = mutableListOf<String>()
        if (config.hasAudio) wanted += Manifest.permission.RECORD_AUDIO
        if (Build.VERSION.SDK_INT >= 33) wanted += Manifest.permission.POST_NOTIFICATIONS
        if (needsLocalNetworkPermission()) wanted += LOCAL_NETWORK
        val missing = wanted.filter { !granted(it) }
        if (missing.isEmpty()) {
            askForCapture(activity)
        } else {
            activity.requestPermissions(missing.toTypedArray(), PERMISSION_REQUEST)
        }
    }

    private fun needsLocalNetworkPermission() =
        Build.VERSION.SDK_INT >= 37 && context.applicationInfo.targetSdkVersion >= 37

    private fun granted(permission: String) =
        context.checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ): Boolean {
        if (requestCode != PERMISSION_REQUEST) return false
        val activity = binding?.activity
        val (config, result) = pending ?: return true
        if (activity == null) return true
        if (needsLocalNetworkPermission() && !granted(LOCAL_NETWORK)) {
            fail(result, "local_network", "Local network access is required to reach the TV.")
            return true
        }
        // Without the audio permission, cast the picture only.
        if (!granted(Manifest.permission.RECORD_AUDIO)) {
            pending = config.copy(internalAudio = false, mic = false) to result
        }
        askForCapture(activity)
        return true
    }

    /** Android asks every time; since 14 the grant cannot be reused. */
    private fun askForCapture(activity: Activity) {
        val manager = activity.getSystemService(MediaProjectionManager::class.java)
        activity.startActivityForResult(manager.createScreenCaptureIntent(), CAPTURE_REQUEST)
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != CAPTURE_REQUEST) return false
        val (config, result) = pending ?: return true
        if (resultCode != Activity.RESULT_OK || data == null) {
            fail(result, "capture_denied", "Screen capture was not allowed.")
            return true
        }
        pending = null
        try {
            CastForegroundService.start(context, config, data)
            result.success(null)
        } catch (e: Exception) {
            result.error("service", e.message, null)
        }
        return true
    }

    private fun fail(result: MethodChannel.Result, code: String, message: String) {
        pending = null
        result.error(code, message, null)
    }

    private fun openHotspotSettings() {
        // The tethering screen has no public action, so fall back to wireless settings.
        for (action in listOf("android.settings.TETHER_SETTINGS", Settings.ACTION_WIRELESS_SETTINGS)) {
            try {
                context.startActivity(Intent(action).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                return
            } catch (e: ActivityNotFoundException) {
                continue
            } catch (e: SecurityException) {
                continue
            }
        }
    }

    // ---------- activity binding ----------

    override fun onAttachedToActivity(activityBinding: ActivityPluginBinding) {
        binding = activityBinding
        activityBinding.addActivityResultListener(this)
        activityBinding.addRequestPermissionsResultListener(this)
    }

    override fun onDetachedFromActivity() {
        displays.hideTestCard()
        binding?.removeActivityResultListener(this)
        binding?.removeRequestPermissionsResultListener(this)
        binding = null
    }

    override fun onReattachedToActivityForConfigChanges(activityBinding: ActivityPluginBinding) =
        onAttachedToActivity(activityBinding)

    override fun onDetachedFromActivityForConfigChanges() = onDetachedFromActivity()

    private companion object {
        const val PERMISSION_REQUEST = 7101
        const val CAPTURE_REQUEST = 7102
        const val LOCAL_NETWORK = "android.permission.ACCESS_LOCAL_NETWORK"
    }
}
