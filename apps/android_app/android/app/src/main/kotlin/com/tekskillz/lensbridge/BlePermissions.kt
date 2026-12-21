package com.tekskillz.lensbridge

import android.Manifest
import android.os.Build

/** Runtime permissions the BLE proximity GATT server and advertiser need. */
object BlePermissions {
    /**
     * Permissions from [required] for [sdkInt] that [isGranted] reports missing. Android 12+
     * needs BLUETOOTH_ADVERTISE (advertising) and BLUETOOTH_CONNECT (GATT server); older
     * versions use install-time BLUETOOTH/BLUETOOTH_ADMIN only.
     */
    fun missing(sdkInt: Int, isGranted: (String) -> Boolean): List<String> =
        required(sdkInt).filterNot(isGranted)

    fun required(sdkInt: Int): List<String> =
        if (sdkInt >= Build.VERSION_CODES.S) {
            listOf(Manifest.permission.BLUETOOTH_ADVERTISE, Manifest.permission.BLUETOOTH_CONNECT)
        } else {
            emptyList()
        }
}
