package com.kastora.engine.display

import android.app.Activity
import android.app.Presentation
import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.hardware.display.DisplayManager
import android.hardware.usb.UsbDevice
import android.hardware.usb.UsbManager
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.Display
import android.view.View
import kotlin.math.abs

/** Wired mode: detects external displays and reports what is known about compatibility. */
class ExternalDisplays(context: Context, private val onChange: () -> Unit) {
    private val manager = context.getSystemService(DisplayManager::class.java)
    private val usb = context.getSystemService(UsbManager::class.java)
    private var testCard: Presentation? = null

    private val listener = object : DisplayManager.DisplayListener {
        override fun onDisplayAdded(displayId: Int) = onChange()
        override fun onDisplayChanged(displayId: Int) {
            if (displayId != Display.DEFAULT_DISPLAY) onChange()
        }

        override fun onDisplayRemoved(displayId: Int) = onChange()
    }

    fun start() = manager.registerDisplayListener(listener, Handler(Looper.getMainLooper()))

    fun stop() {
        manager.unregisterDisplayListener(listener)
        hideTestCard()
    }

    /** Presentation displays: HDMI and DisplayPort outputs, and wireless displays. */
    private fun external(): List<Display> =
        manager.getDisplays(DisplayManager.DISPLAY_CATEGORY_PRESENTATION).toList()

    fun report(): Map<String, Any> {
        val displays = external()
        val devices = usb?.deviceList?.values.orEmpty()
        // Android has no public "supports DisplayPort Alt Mode" query, so this is evidence
        // based: a picture proves support, a USB billboard device indicates failure.
        val (support, advice) = when {
            displays.isNotEmpty() ->
                "connected" to "The system is mirroring to the display. Turn the phone sideways to fill a TV."
            devices.any(::isBillboard) ->
                "altModeFailed" to "The adapter is attached but video was not negotiated. This phone or cable " +
                    "probably lacks USB-C DisplayPort Alt Mode. Try a DisplayLink adapter or use wireless casting."
            devices.any { it.vendorId == DISPLAYLINK_VENDOR_ID } ->
                "displayLink" to "DisplayLink adapter found. Install and open the DisplayLink Presenter app, " +
                    "then allow screen capture."
            else ->
                "unknown" to "No display detected. Check that the phone's specifications list DisplayPort Alt Mode " +
                    "(or video output) for USB-C, and use a USB-C to HDMI adapter. Without it, a DisplayLink " +
                    "adapter with its driver app can work."
        }
        return mapOf(
            "type" to "display",
            "support" to support,
            "advice" to advice,
            "displays" to displays.map {
                mapOf(
                    "name" to it.name,
                    "width" to it.mode.physicalWidth,
                    "height" to it.mode.physicalHeight,
                    "refreshHz" to it.mode.refreshRate.toDouble(),
                )
            },
        )
    }

    private fun isBillboard(device: UsbDevice) =
        device.deviceClass == USB_CLASS_BILLBOARD ||
            (0 until device.interfaceCount).any {
                device.getInterface(it).interfaceClass == USB_CLASS_BILLBOARD
            }

    /**
     * Draws a full-screen 16:9 check picture on the external display. A Presentation is
     * tied to the visible activity, so mirroring resumes when the user leaves the app.
     */
    fun showTestCard(activity: Activity): Boolean {
        hideTestCard()
        val display = external().firstOrNull() ?: return false
        val card = object : Presentation(activity, display) {
            override fun onCreate(savedInstanceState: Bundle?) {
                super.onCreate(savedInstanceState)
                bestWideMode(display)?.let { mode ->
                    window?.let { it.attributes = it.attributes.apply { preferredDisplayModeId = mode.modeId } }
                }
                setContentView(TestCardView(context))
            }
        }
        return runCatching { card.show() }.onSuccess { testCard = card }.isSuccess
    }

    fun hideTestCard() {
        testCard?.dismiss()
        testCard = null
    }

    /** Largest 16:9 mode, then highest refresh rate. */
    private fun bestWideMode(display: Display): Display.Mode? = display.supportedModes
        .filter { abs(it.physicalWidth * 9 - it.physicalHeight * 16) < 32 }
        .maxWithOrNull(compareBy<Display.Mode> { it.physicalWidth }.thenBy { it.refreshRate })

    private class TestCardView(context: Context) : View(context) {
        private val paint = Paint(Paint.ANTI_ALIAS_FLAG)

        override fun onDraw(canvas: Canvas) {
            canvas.drawColor(Color.BLACK)
            val bar = width / COLORS.size.toFloat()
            COLORS.forEachIndexed { i, color ->
                paint.color = color
                canvas.drawRect(i * bar, height * 0.65f, (i + 1) * bar, height.toFloat(), paint)
            }
            // A border touching all four edges shows whether the TV crops the picture.
            paint.color = Color.WHITE
            paint.style = Paint.Style.STROKE
            paint.strokeWidth = 8f
            canvas.drawRect(4f, 4f, width - 4f, height - 4f, paint)
            paint.style = Paint.Style.FILL
            paint.textAlign = Paint.Align.CENTER
            paint.textSize = height / 12f
            canvas.drawText("Kastora · $width × $height", width / 2f, height * 0.35f, paint)
        }

        private companion object {
            val COLORS = intArrayOf(
                Color.WHITE, Color.YELLOW, Color.CYAN, Color.GREEN, Color.MAGENTA, Color.RED, Color.BLUE,
            )
        }
    }

    private companion object {
        const val USB_CLASS_BILLBOARD = 0x11
        const val DISPLAYLINK_VENDOR_ID = 0x17E9
    }
}
