package com.tekskillz.lensbridge

import android.Manifest
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.hardware.usb.UsbAccessory
import android.hardware.usb.UsbManager
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.BatteryManager
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.provider.Settings
import android.view.WindowManager
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.net.Inet4Address
import java.net.NetworkInterface

/**
 * Primary Flutter host activity binding:
 * - Zero-copy Impeller `TextureRegistry.SurfaceProducer` local camera preview
 * - `CameraEncoderPipeline` (`Camera2` -> hardware `MediaCodec` HEVC/H.264 -> JNI)
 * - `AudioCapturePipeline` (48 kHz low-latency `AudioRecord` -> JNI Opus)
 * - Two-tier Android 14–16+ Foreground Services (`CompanionBleService` & `CameraStreamService`)
 * - `#000000` OLED Blackout window brightness dimming & preview detachment.
 */
class MainActivity : FlutterActivity() {
    companion object {
        private const val CHANNEL_NAME = "com.tekskillz.lensbridge/android_native"
        private const val REQ_MEDIA_PERMISSIONS = 5101
        private const val REQ_MICROPHONE_PERMISSION = 5102
    }

    private var methodChannel: MethodChannel? = null
    private var surfaceProducer: TextureRegistry.SurfaceProducer? = null
    private var cameraPipeline: CameraEncoderPipeline? = null
    private var captureOrientationLock = CaptureOrientation.Lock.AUTO
    private var captureQuarterTurns = 0
    private var audioPipeline: AudioCapturePipeline? = null
    private var pendingStartStreamParams: PendingStartStream? = null

    /** Audio was requested for the running stream but RECORD_AUDIO is not granted yet. */
    private var audioAwaitingPermission = false

    private data class PendingStartStream(
        val width: Int,
        val height: Int,
        val fps: Int,
        val bitrateKbps: Int,
        val useHevc: Boolean,
        val lensId: String,
        val zoom: Float,
        val enableAudio: Boolean,
    )

    /**
     * Lets the Rust reconnect find the Mac over mDNS when its saved address is stale. Android
     * drops inbound multicast unless an app holds this lock, and CameraStreamService only holds
     * its own while streaming, i.e. never during an idle reconnect.
     */
    private var reconnectMulticastLock: WifiManager.MulticastLock? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        val wifi = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
        reconnectMulticastLock = wifi?.createMulticastLock("LensBridge::ReconnectMdns")?.apply {
            setReferenceCounted(false)
            runCatching { acquire() }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        if (intent.getBooleanExtra(QuickMountTileService.EXTRA_QUICK_MOUNT_ARM, false)) {
            methodChannel?.invokeMethod("onQuickMountRequested", true)
        }
        if (intent.action == UsbManager.ACTION_USB_ACCESSORY_ATTACHED) {
            methodChannel?.invokeMethod("onUsbAccessoryAttached", true)
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // Touch NativeMediaBridge once so liblensbridge_ffi.so loads early.
        val _loaded = NativeMediaBridge.isLoaded

        val producer = flutterEngine.renderer.createSurfaceProducer()
        producer.setSize(1280, 720)
        surfaceProducer = producer

        val cam = CameraEncoderPipeline(applicationContext).also {
            it.setPreviewSurface(producer.surface)
            it.setCaptureOrientation(captureOrientationLock, captureQuarterTurns)
        }
        producer.setCallback(
            object : TextureRegistry.SurfaceProducer.Callback {
                override fun onSurfaceAvailable() {
                    cam.setPreviewSurface(producer.surface)
                }

                override fun onSurfaceCleanup() {
                    cam.setPreviewSurface(null)
                }
            }
        )
        cameraPipeline = cam
        audioPipeline = AudioCapturePipeline()

        val ch = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL_NAME)
        ch.setMethodCallHandler { call, result ->
            handleMethodCall(call, result)
        }
        methodChannel = ch

        CompanionBleService.mountStateListener = { mounted ->
            runOnUiThread {
                methodChannel?.invokeMethod("onStationaryMountChanged", mounted)
            }
        }
        CameraStreamService.telemetryListener = { batteryPct, isCharging, thermalLevel ->
            runOnUiThread {
                methodChannel?.invokeMethod(
                    "onDeviceHealthChanged",
                    mapOf(
                        "batteryPercent" to batteryPct,
                        "isCharging" to isCharging,
                        "thermalLevel" to thermalLevel,
                    ),
                )
            }
        }
    }

    override fun onDestroy() {
        reconnectMulticastLock?.let { lock -> if (lock.isHeld) lock.release() }
        reconnectMulticastLock = null
        CompanionBleService.mountStateListener = null
        CameraStreamService.telemetryListener = null
        audioPipeline?.stop()
        cameraPipeline?.stop()
        surfaceProducer?.release()
        surfaceProducer = null
        if (!isChangingConfigurations) {
            // The camera is gone with this activity: release the foreground service's wake and
            // Wi-Fi locks and end the Rust session so the Mac sees the phone leave at once.
            stopService(Intent(this, CameraStreamService::class.java))
            if (NativeMediaBridge.isLoaded) {
                NativeMediaBridge.nativeDisconnectSession()
            }
        }
        super.onDestroy()
    }

    private fun handleMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "getDeviceStatus" -> {
                val (battPct, charging) = readBatteryState()
                result.success(
                    mapOf(
                        "previewTextureId" to (surfaceProducer?.id() ?: -1L),
                        "deviceModel" to "${Build.MANUFACTURER} ${Build.MODEL}".trim(),
                        "manufacturer" to Build.MANUFACTURER,
                        "sdkInt" to Build.VERSION.SDK_INT,
                        "hasCameraPermission" to hasPermission(Manifest.permission.CAMERA),
                        "hasMicPermission" to hasPermission(Manifest.permission.RECORD_AUDIO),
                        "canUseFullScreenIntent" to canWakeFromFullScreenIntent(),
                        "ignoringBatteryOptimizations" to isIgnoringBatteryOpt(),
                        "usbAccessoryAttached" to hasAttachedLensBridgeUsbAccessory(),
                        "localIpv4Addresses" to discoverLocalIpv4Addresses(),
                        "batteryPercent" to battPct,
                        "isCharging" to charging,
                        "thermalLevel" to readCurrentThermalLevel(),
                        "stationaryMounted" to CompanionBleService.stationaryMounted,
                    )
                )
            }

            "requestMediaPermissions" -> {
                requestRequiredPermissions()
                result.success(true)
            }

            "discoverOpticalLenses" -> {
                val lenses = cameraPipeline?.discoverOpticalLenses()?.map { it.toMap() }
                    ?: emptyList()
                result.success(lenses)
            }

            "startCompanionStandbyService" -> {
                val gattBytes = call.argument<ByteArray>("gattPayload")
                val svcIntent = Intent(this, CompanionBleService::class.java).apply {
                    if (gattBytes != null) {
                        putExtra(CompanionBleService.EXTRA_GATT_PAYLOAD, gattBytes)
                    }
                }
                startForegroundCompat(svcIntent)
                result.success(true)
            }

            "applyHardwareCommand" -> {
                val cmdType = call.argument<String>("commandType") ?: ""
                applyRustHardwareCommand(cmdType, call)
                result.success(true)
            }

            "setCaptureOrientation" -> {
                captureOrientationLock =
                    CaptureOrientation.Lock.fromWire(call.argument<String>("lock"))
                captureQuarterTurns = call.argument<Int>("quarterTurns") ?: 0
                cameraPipeline?.setCaptureOrientation(captureOrientationLock, captureQuarterTurns)
                result.success(true)
            }

            "setOledBlackoutWindow" -> {
                val enabled = call.argument<Boolean>("enabled") ?: false
                applyOledBlackoutBrightness(enabled)
                cameraPipeline?.setOledBlackout(enabled)
                result.success(true)
            }

            "openFullScreenIntentSettings" -> {
                openFullScreenWakeSettings()
                result.success(true)
            }

            "openBatteryOptimizationSettings" -> {
                openBatteryUnrestrictedSettings()
                result.success(true)
            }

            else -> result.notImplemented()
        }
    }

    private fun applyRustHardwareCommand(cmdType: String, call: MethodCall) {
        val cam = cameraPipeline ?: return
        when (cmdType) {
            "start_stream", "update_format" -> {
                val width = call.argument<Int>("width") ?: 1920
                val height = call.argument<Int>("height") ?: 1080
                val fps = call.argument<Int>("fps") ?: 60
                val bitrateKbps = call.argument<Int>("bitrateKbps") ?: 12_000
                val useHevc = call.argument<Boolean>("useHevc") ?: true
                val lensId = call.argument<String>("lensId") ?: "0"
                val zoom = (call.argument<Double>("zoomRatio") ?: 1.0).toFloat()
                val enableAudio = call.argument<Boolean>("flagEnabled") ?: true

                if (!hasPermission(Manifest.permission.CAMERA)) {
                    pendingStartStreamParams = PendingStartStream(
                        width = width,
                        height = height,
                        fps = fps,
                        bitrateKbps = bitrateKbps,
                        useHevc = useHevc,
                        lensId = lensId,
                        zoom = zoom,
                        enableAudio = enableAudio && cmdType == "start_stream",
                    )
                    requestRequiredPermissions()
                    return
                }
                pendingStartStreamParams = null
                startCameraAndAudioPipeline(
                    cam = cam,
                    width = width,
                    height = height,
                    fps = fps,
                    bitrateKbps = bitrateKbps,
                    useHevc = useHevc,
                    lensId = lensId,
                    zoom = zoom,
                    startAudio = cmdType == "start_stream" && enableAudio,
                )
            }

            "stop_stream" -> {
                pendingStartStreamParams = null
                audioAwaitingPermission = false
                audioPipeline?.stop()
                cam.stop()
                stopService(Intent(this, CameraStreamService::class.java))
            }

            "request_keyframe" -> cam.requestInstantSyncKeyframe()

            "set_lens", "set_zoom" -> {
                val lensId = call.argument<String>("lensId") ?: "0"
                val zoom = (call.argument<Double>("zoomRatio") ?: 1.0).toFloat()
                cam.setLensAndZoom(lensId, zoom)
            }

            "set_exposure" -> {
                val ev = (call.argument<Double>("evOffset") ?: 0.0).toFloat()
                cam.setExposureCompensationEv(ev)
            }

            "toggle_torch" -> {
                val on = call.argument<Boolean>("flagEnabled") ?: false
                cam.setTorch(on)
            }

            "set_oled_blackout" -> {
                val on = call.argument<Boolean>("flagEnabled") ?: false
                applyOledBlackoutBrightness(on)
                cam.setOledBlackout(on)
            }
        }
    }

    private fun startCameraAndAudioPipeline(
        cam: CameraEncoderPipeline,
        width: Int,
        height: Int,
        fps: Int,
        bitrateKbps: Int,
        useHevc: Boolean,
        lensId: String,
        zoom: Float,
        startAudio: Boolean,
    ) {
        val micGranted = hasPermission(Manifest.permission.RECORD_AUDIO)
        startStreamService(includeMicrophone = startAudio && micGranted)
        surfaceProducer?.setSize(width.coerceAtMost(1920), height.coerceAtMost(1080))
        cam.setPreviewSurface(surfaceProducer?.surface)
        cam.startOrReconfigure(
            width = width,
            height = height,
            fps = fps,
            bitrateKbps = bitrateKbps,
            useHevc = useHevc,
            cameraId = lensId,
            zoomRatio = zoom,
        )
        audioAwaitingPermission = startAudio && !micGranted
        if (startAudio && micGranted) {
            audioPipeline?.start()
        } else if (audioAwaitingPermission) {
            // Video streams now; audio joins once the user allows the microphone.
            ActivityCompat.requestPermissions(
                this,
                arrayOf(Manifest.permission.RECORD_AUDIO),
                REQ_MICROPHONE_PERMISSION,
            )
        }
    }

    private fun startStreamService(includeMicrophone: Boolean) {
        startForegroundCompat(
            Intent(this, CameraStreamService::class.java)
                .putExtra(CameraStreamService.EXTRA_INCLUDE_MICROPHONE, includeMicrophone),
        )
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        val bleReady = BlePermissions.missing(Build.VERSION.SDK_INT) { hasPermission(it) }.isEmpty()
        if (bleReady && permissions.any { it in BlePermissions.required(Build.VERSION.SDK_INT) }) {
            // The standby service started before these were granted; let it advertise now.
            startForegroundCompat(
                Intent(this, CompanionBleService::class.java)
                    .setAction(CompanionBleService.ACTION_RETRY_ADVERTISING),
            )
        }
        if (audioAwaitingPermission && hasPermission(Manifest.permission.RECORD_AUDIO)) {
            audioAwaitingPermission = false
            // Re-declare the service with the microphone type before capturing audio.
            startStreamService(includeMicrophone = true)
            audioPipeline?.start()
        }
        if (requestCode == REQ_MEDIA_PERMISSIONS && hasPermission(Manifest.permission.CAMERA)) {
            val pending = pendingStartStreamParams ?: return
            val cam = cameraPipeline ?: return
            pendingStartStreamParams = null
            startCameraAndAudioPipeline(
                cam = cam,
                width = pending.width,
                height = pending.height,
                fps = pending.fps,
                bitrateKbps = pending.bitrateKbps,
                useHevc = pending.useHevc,
                lensId = pending.lensId,
                zoom = pending.zoom,
                startAudio = pending.enableAudio,
            )
        }
    }

    private fun applyOledBlackoutBrightness(blackout: Boolean) {
        val lp = window.attributes
        lp.screenBrightness = if (blackout) {
            0.005f
        } else {
            WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE
        }
        window.attributes = lp
    }

    private fun hasPermission(permission: String): Boolean =
        ContextCompat.checkSelfPermission(this, permission) ==
            PackageManager.PERMISSION_GRANTED

    private fun requestRequiredPermissions() {
        val perms = mutableListOf(
            Manifest.permission.CAMERA,
            Manifest.permission.RECORD_AUDIO,
        )
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            perms.add(Manifest.permission.BLUETOOTH_ADVERTISE)
            perms.add(Manifest.permission.BLUETOOTH_CONNECT)
            perms.add(Manifest.permission.BLUETOOTH_SCAN)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            perms.add(Manifest.permission.POST_NOTIFICATIONS)
        }
        ActivityCompat.requestPermissions(this, perms.toTypedArray(), REQ_MEDIA_PERMISSIONS)
    }

    private fun startForegroundCompat(intent: Intent) {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                startForegroundService(intent)
            } else {
                startService(intent)
            }
        } catch (_: Exception) {
        }
    }

    private fun canWakeFromFullScreenIntent(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            return true
        }
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        return nm.canUseFullScreenIntent()
    }

    private fun isIgnoringBatteryOpt(): Boolean {
        val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
        return pm.isIgnoringBatteryOptimizations(packageName)
    }

    private fun openFullScreenWakeSettings() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            val intent = Intent(
                Settings.ACTION_MANAGE_APP_USE_FULL_SCREEN_INTENT,
                Uri.parse("package:$packageName"),
            )
            startActivity(intent)
        }
    }

    private fun openBatteryUnrestrictedSettings() {
        val intent = Intent(
            Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
            Uri.parse("package:$packageName"),
        )
        startActivity(intent)
    }

    private fun hasAttachedLensBridgeUsbAccessory(): Boolean {
        val usb = getSystemService(Context.USB_SERVICE) as? UsbManager ?: return false
        val list: Array<UsbAccessory> = usb.accessoryList ?: return false
        return list.any { it.manufacturer == "Tekskillz" }
    }

    private fun readBatteryState(): Pair<Int, Boolean> {
        val b = registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        val level = b?.getIntExtra(BatteryManager.EXTRA_LEVEL, 100) ?: 100
        val scale = b?.getIntExtra(BatteryManager.EXTRA_SCALE, 100) ?: 100
        val status = b?.getIntExtra(BatteryManager.EXTRA_STATUS, -1) ?: -1
        val pct = if (scale > 0) ((level * 100) / scale).coerceIn(0, 100) else 100
        val charging = status == BatteryManager.BATTERY_STATUS_CHARGING ||
            status == BatteryManager.BATTERY_STATUS_FULL
        return pct to charging
    }

    private fun readCurrentThermalLevel(): Int {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            return 0
        }
        val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
        return when (pm.currentThermalStatus) {
            PowerManager.THERMAL_STATUS_NONE -> 0
            PowerManager.THERMAL_STATUS_LIGHT -> 1
            PowerManager.THERMAL_STATUS_MODERATE -> 2
            PowerManager.THERMAL_STATUS_SEVERE -> 3
            else -> 4
        }
    }

    private fun discoverLocalIpv4Addresses(): List<String> {
        val out = mutableListOf<String>()
        try {
            val interfaces = NetworkInterface.getNetworkInterfaces() ?: return listOf("127.0.0.1")
            for (iface in interfaces) {
                if (!iface.isUp || iface.isLoopback) continue
                for (addr in iface.inetAddresses) {
                    if (addr is Inet4Address && !addr.isLoopbackAddress) {
                        val ip = addr.hostAddress ?: continue
                        if (!out.contains(ip)) {
                            out.add(ip)
                        }
                    }
                }
            }
        } catch (_: Exception) {
        }
        return if (out.isEmpty()) listOf("127.0.0.1") else out
    }
}
