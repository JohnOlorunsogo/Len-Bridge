package com.tekskillz.lensbridge

import android.annotation.SuppressLint
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattServer
import android.bluetooth.BluetoothGattServerCallback
import android.bluetooth.BluetoothGattService
import android.bluetooth.BluetoothManager
import android.bluetooth.le.AdvertiseCallback
import android.bluetooth.le.AdvertiseData
import android.bluetooth.le.AdvertiseSettings
import android.bluetooth.le.BluetoothLeAdvertiser
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.os.Build
import android.os.IBinder
import android.os.ParcelUuid
import android.os.SystemClock
import android.util.Log
import java.util.UUID
import kotlin.math.abs
import kotlin.math.sqrt

/**
 * Tier-1 Android 14–16+ `connectedDevice` Foreground Service (`0 W` camera drain):
 * 1. Hosts the BLE GATT proximity bootstrap service (`7B93E100-5C4F-4E9B-8A1A-4C454E534252`)
 *    so macOS can discover direct LAN/USB-NCM IPs even under corporate VPNs (Twingate).
 * 2. Runs a low-power `TYPE_GRAVITY` + `TYPE_GYROSCOPE` Stationary Landscape Lid-Mount
 *    Detector that arms Continuity auto-wake when the phone is clipped onto a MacBook lid.
 */
class CompanionBleService : Service(), SensorEventListener {
    companion object {
        private const val TAG = "LensBridgeBleSvc"
        private const val CHANNEL_ID = "lensbridge_companion_ble"
        private const val NOTIFICATION_ID = 4201
        const val EXTRA_GATT_PAYLOAD = "gatt_payload"

        /** Start action sent after Bluetooth permissions are granted: retry advertising. */
        const val ACTION_RETRY_ADVERTISING = "com.tekskillz.lensbridge.action.RETRY_BLE_ADVERTISING"

        val SERVICE_UUID: UUID = UUID.fromString("7B93E100-5C4F-4E9B-8A1A-4C454E534252")
        val ENDPOINT_CHAR_UUID: UUID = UUID.fromString("7B93E101-5C4F-4E9B-8A1A-4C454E534252")

        @Volatile
        var stationaryMounted: Boolean = false
            private set

        @Volatile
        var mountStateListener: ((Boolean) -> Unit)? = null
    }

    private var sensorManager: SensorManager? = null
    private var gattServer: BluetoothGattServer? = null
    private var advertiser: BluetoothLeAdvertiser? = null
    private var advertisedPayload: ByteArray = ByteArray(0)

    private var landscapeGravityValid: Boolean = false
    private var stillnessStartElapsedMs: Long = 0L

    private val advertiseCallback = object : AdvertiseCallback() {
        override fun onStartFailure(errorCode: Int) {
            Log.w(TAG, "BLE proximity advertise start failed: code=$errorCode")
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        startForegroundWithType()
        startStationaryMountSensors()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        intent?.getByteArrayExtra(EXTRA_GATT_PAYLOAD)?.let { payload ->
            if (payload.isNotEmpty()) {
                advertisedPayload = payload
            }
        }
        // Every start (first launch, payload refresh, or ACTION_RETRY_ADVERTISING once the
        // user grants Bluetooth permissions) retries whatever has not come up yet.
        if (advertisedPayload.isNotEmpty()) {
            ensureBleGattAdvertising()
        }
        return START_STICKY
    }

    override fun onDestroy() {
        stopBleGattAdvertising()
        sensorManager?.unregisterListener(this)
        super.onDestroy()
    }

    private fun startForegroundWithType() {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val ch = NotificationChannel(
                CHANNEL_ID,
                "LensBridge Continuity Standby",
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
            .setContentTitle("LensBridge Armed for Mac")
            .setContentText("0 W camera standby · BLE proximity & lid-mount sensing active")
            .setSmallIcon(android.R.drawable.ic_menu_camera)
            .setOngoing(true)
            .build()

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE,
            )
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }

    private fun startStationaryMountSensors() {
        val sm = getSystemService(Context.SENSOR_SERVICE) as? SensorManager ?: return
        sensorManager = sm
        sm.getDefaultSensor(Sensor.TYPE_GRAVITY)?.let {
            sm.registerListener(this, it, SensorManager.SENSOR_DELAY_NORMAL)
        }
        sm.getDefaultSensor(Sensor.TYPE_GYROSCOPE)?.let {
            sm.registerListener(this, it, SensorManager.SENSOR_DELAY_NORMAL)
        }
    }

    override fun onSensorChanged(event: SensorEvent) {
        when (event.sensor.type) {
            Sensor.TYPE_GRAVITY -> {
                val gx = abs(event.values[0])
                val gy = abs(event.values[1])
                val gz = abs(event.values[2])
                // Landscape lid-mount posture: horizontal long-edge gravity dominant (gx > 7.8),
                // upright screen tilt (gz < 5.5), minimal portrait tilt (gy < 3.0).
                landscapeGravityValid = (gx > 7.8f && gy < 3.0f && gz < 5.5f)
                if (!landscapeGravityValid) {
                    stillnessStartElapsedMs = 0L
                    updateMountedState(false)
                }
            }

            Sensor.TYPE_GYROSCOPE -> {
                val wx = event.values[0]
                val wy = event.values[1]
                val wz = event.values[2]
                val omega = sqrt(wx * wx + wy * wy + wz * wz)
                val now = SystemClock.elapsedRealtime()
                if (landscapeGravityValid && omega < 0.045f) {
                    if (stillnessStartElapsedMs == 0L) {
                        stillnessStartElapsedMs = now
                    } else if (now - stillnessStartElapsedMs >= 1_400L) {
                        updateMountedState(true)
                    }
                } else if (omega > 0.22f) {
                    stillnessStartElapsedMs = 0L
                    updateMountedState(false)
                }
            }
        }
    }

    override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) {}

    private fun updateMountedState(next: Boolean) {
        if (stationaryMounted == next) {
            return
        }
        stationaryMounted = next
        mountStateListener?.invoke(next)
    }

    @SuppressLint("MissingPermission")
    private fun ensureBleGattAdvertising() {
        val bm = getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager ?: return
        val adapter = bm.adapter ?: return
        if (!adapter.isEnabled) {
            return
        }
        val missing = BlePermissions.missing(Build.VERSION.SDK_INT) {
            checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED
        }
        if (missing.isNotEmpty()) {
            Log.i(TAG, "BLE proximity waiting for permissions: $missing")
            return
        }

        try {
            if (gattServer == null) {
                val server = bm.openGattServer(
                    this,
                    object : BluetoothGattServerCallback() {
                        override fun onCharacteristicReadRequest(
                            device: BluetoothDevice,
                            requestId: Int,
                            offset: Int,
                            characteristic: BluetoothGattCharacteristic,
                        ) {
                            if (characteristic.uuid != ENDPOINT_CHAR_UUID) {
                                gattServer?.sendResponse(
                                    device,
                                    requestId,
                                    BluetoothGatt.GATT_FAILURE,
                                    0,
                                    null,
                                )
                                return
                            }
                            val slice = if (offset >= advertisedPayload.size) {
                                ByteArray(0)
                            } else {
                                advertisedPayload.copyOfRange(offset, advertisedPayload.size)
                            }
                            gattServer?.sendResponse(
                                device,
                                requestId,
                                BluetoothGatt.GATT_SUCCESS,
                                offset,
                                slice,
                            )
                        }
                    },
                )
                val characteristic = BluetoothGattCharacteristic(
                    ENDPOINT_CHAR_UUID,
                    BluetoothGattCharacteristic.PROPERTY_READ,
                    BluetoothGattCharacteristic.PERMISSION_READ,
                )
                val service = BluetoothGattService(
                    SERVICE_UUID,
                    BluetoothGattService.SERVICE_TYPE_PRIMARY,
                )
                service.addCharacteristic(characteristic)
                server?.addService(service)
                gattServer = server
            }

            if (advertiser == null) {
                val adv = adapter.bluetoothLeAdvertiser ?: return
                val settings = AdvertiseSettings.Builder()
                    .setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_LOW_POWER)
                    .setConnectable(true)
                    .setTxPowerLevel(AdvertiseSettings.ADVERTISE_TX_POWER_MEDIUM)
                    .build()
                val data = AdvertiseData.Builder()
                    .setIncludeDeviceName(false)
                    .addServiceUuid(ParcelUuid(SERVICE_UUID))
                    .build()
                adv.startAdvertising(settings, data, advertiseCallback)
                advertiser = adv
            }
        } catch (err: Exception) {
            Log.w(TAG, "BLE GATT setup skipped (missing runtime permission): ${err.message}")
        }
    }

    @SuppressLint("MissingPermission")
    private fun stopBleGattAdvertising() {
        try {
            advertiser?.stopAdvertising(advertiseCallback)
        } catch (_: Exception) {
        }
        advertiser = null
        try {
            gattServer?.close()
        } catch (_: Exception) {
        }
        gattServer = null
    }
}
