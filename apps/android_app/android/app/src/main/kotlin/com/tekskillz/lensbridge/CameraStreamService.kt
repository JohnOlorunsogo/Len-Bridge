package com.tekskillz.lensbridge

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.net.wifi.WifiManager
import android.os.BatteryManager
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.util.Log

/**
 * Tier-2 Android 14–16+ `camera|microphone` Foreground Service active strictly
 * while streaming Continuity video/audio to macOS:
 * - Acquires `PARTIAL_WAKE_LOCK` so CPU/Rust threads never suspend during OLED Blackout
 * - Acquires `WIFI_MODE_FULL_LOW_LATENCY` eliminating 80 ms Wi-Fi PS-Poll sleep spikes
 * - Acquires `WifiManager.MulticastLock` for Bonjour/mDNS discovery
 * - Registers `PowerManager.OnThermalStatusChangedListener` to step encoder load down
 *   gracefully (`4K60 -> 1080p60 -> 1080p30 -> 720p30`) before OS thermal kill.
 */
class CameraStreamService : Service() {
    companion object {
        private const val TAG = "LensBridgeStreamSvc"
        private const val CHANNEL_ID = "lensbridge_active_stream"
        private const val NOTIFICATION_ID = 4202

        /** Boolean extra: also declare the microphone foreground-service type (audio streaming). */
        const val EXTRA_INCLUDE_MICROPHONE = "com.tekskillz.lensbridge.extra.INCLUDE_MICROPHONE"

        @Volatile
        var currentThermalLevel: Int = 0
            private set

        @Volatile
        var telemetryListener: ((Int, Boolean, Int) -> Unit)? = null
    }

    private var cpuWakeLock: PowerManager.WakeLock? = null
    private var lowLatencyWifiLock: WifiManager.WifiLock? = null
    private var multicastLock: WifiManager.MulticastLock? = null
    private var powerManager: PowerManager? = null
    private var thermalCallback: PowerManager.OnThermalStatusChangedListener? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        acquireRadioAndCpuLocks()
        registerThermalGovernor()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // Declared on every start so audio can be added once RECORD_AUDIO is granted.
        val includeMic = intent?.getBooleanExtra(EXTRA_INCLUDE_MICROPHONE, false) ?: false
        if (!startStreamForeground(includeMic)) {
            stopSelf()
            return START_NOT_STICKY
        }
        emitBatteryAndThermalSnapshot()
        // Not sticky: a restart without the activity would hold wake locks with no camera.
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        unregisterThermalGovernor()
        releaseRadioAndCpuLocks()
        super.onDestroy()
    }

    /** Enters the foreground with only the types whose permissions are granted. */
    private fun startStreamForeground(includeMicrophone: Boolean): Boolean {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val ch = NotificationChannel(
                CHANNEL_ID,
                "LensBridge Active Camera Stream",
                NotificationManager.IMPORTANCE_LOW,
            )
            nm.createNotificationChannel(ch)
        }
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        val notification = builder
            .setContentTitle("Streaming to Mac (LensBridge Camera)")
            .setContentText("Hardware HEVC zero-copy encoder + low-latency Wi-Fi lock active")
            .setSmallIcon(android.R.drawable.presence_video_online)
            .setOngoing(true)
            .build()

        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            startForeground(NOTIFICATION_ID, notification)
            return true
        }
        val types = StreamServiceTypes.forStream(
            includeMicrophone = includeMicrophone,
            cameraGranted = isGranted(Manifest.permission.CAMERA),
            microphoneGranted = isGranted(Manifest.permission.RECORD_AUDIO),
        )
        if (types == 0) {
            Log.w(TAG, "CAMERA not granted; not entering foreground")
            return false
        }
        return try {
            startForeground(NOTIFICATION_ID, notification, types)
            true
        } catch (e: SecurityException) {
            Log.e(TAG, "startForeground rejected for types=$types: ${e.message}")
            false
        }
    }

    private fun isGranted(permission: String): Boolean =
        checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED

    private fun acquireRadioAndCpuLocks() {
        val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
        powerManager = pm
        cpuWakeLock = pm.newWakeLock(
            PowerManager.PARTIAL_WAKE_LOCK,
            "LensBridge::ContinuityStreamWakeLock",
        ).apply {
            setReferenceCounted(false)
            acquire()
        }

        val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
        if (wm != null) {
            val wifiMode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                WifiManager.WIFI_MODE_FULL_LOW_LATENCY
            } else {
                @Suppress("DEPRECATION")
                WifiManager.WIFI_MODE_FULL_HIGH_PERF
            }
            lowLatencyWifiLock = wm.createWifiLock(
                wifiMode,
                "LensBridge::LowLatencyUdpLock",
            ).apply {
                setReferenceCounted(false)
                acquire()
            }

            multicastLock = wm.createMulticastLock("LensBridge::MdnsLock").apply {
                setReferenceCounted(false)
                acquire()
            }
        }
    }

    private fun releaseRadioAndCpuLocks() {
        try {
            if (lowLatencyWifiLock?.isHeld == true) {
                lowLatencyWifiLock?.release()
            }
        } catch (_: Exception) {
        }
        lowLatencyWifiLock = null

        try {
            if (multicastLock?.isHeld == true) {
                multicastLock?.release()
            }
        } catch (_: Exception) {
        }
        multicastLock = null

        try {
            if (cpuWakeLock?.isHeld == true) {
                cpuWakeLock?.release()
            }
        } catch (_: Exception) {
        }
        cpuWakeLock = null
    }

    private fun registerThermalGovernor() {
        val pm = powerManager ?: return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            currentThermalLevel = mapThermalStatus(pm.currentThermalStatus)
            val listener = PowerManager.OnThermalStatusChangedListener { status ->
                currentThermalLevel = mapThermalStatus(status)
                Log.i(TAG, "Android thermal level changed -> $currentThermalLevel")
                emitBatteryAndThermalSnapshot()
            }
            pm.addThermalStatusListener(listener)
            thermalCallback = listener
        }
    }

    private fun unregisterThermalGovernor() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val cb = thermalCallback
            if (cb != null) {
                powerManager?.removeThermalStatusListener(cb)
            }
        }
        thermalCallback = null
    }

    private fun emitBatteryAndThermalSnapshot() {
        val battIntent = registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        val level = battIntent?.getIntExtra(BatteryManager.EXTRA_LEVEL, 100) ?: 100
        val scale = battIntent?.getIntExtra(BatteryManager.EXTRA_SCALE, 100) ?: 100
        val status = battIntent?.getIntExtra(BatteryManager.EXTRA_STATUS, -1) ?: -1
        val pct = if (scale > 0) ((level * 100) / scale).coerceIn(0, 100) else 100
        val charging = status == BatteryManager.BATTERY_STATUS_CHARGING ||
            status == BatteryManager.BATTERY_STATUS_FULL
        telemetryListener?.invoke(pct, charging, currentThermalLevel)
    }

    private fun mapThermalStatus(osStatus: Int): Int = when (osStatus) {
        PowerManager.THERMAL_STATUS_NONE -> 0
        PowerManager.THERMAL_STATUS_LIGHT -> 1
        PowerManager.THERMAL_STATUS_MODERATE -> 2
        PowerManager.THERMAL_STATUS_SEVERE -> 3
        else -> 4
    }
}
