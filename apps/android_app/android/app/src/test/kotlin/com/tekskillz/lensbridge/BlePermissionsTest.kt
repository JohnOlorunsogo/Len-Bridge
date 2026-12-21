package com.tekskillz.lensbridge

import android.Manifest
import org.junit.Assert.assertEquals
import org.junit.Test

class BlePermissionsTest {
    @Test
    fun android12NeedsAdvertiseAndConnect() {
        assertEquals(
            listOf(Manifest.permission.BLUETOOTH_ADVERTISE, Manifest.permission.BLUETOOTH_CONNECT),
            BlePermissions.missing(31) { false },
        )
        assertEquals(
            listOf(Manifest.permission.BLUETOOTH_CONNECT),
            BlePermissions.missing(34) { it == Manifest.permission.BLUETOOTH_ADVERTISE },
        )
        assertEquals(emptyList<String>(), BlePermissions.missing(34) { true })
    }

    @Test
    fun olderAndroidNeedsNoRuntimeBlePermission() {
        assertEquals(emptyList<String>(), BlePermissions.missing(30) { false })
    }
}
