package com.tekskillz.lensbridge

import android.content.pm.ServiceInfo
import org.junit.Assert.assertEquals
import org.junit.Test

class StreamServiceTypesTest {
    private val camera = ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA
    private val mic = ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE

    @Test
    fun microphoneTypeRequiresRecordAudioPermission() {
        // QR pairing path: only CAMERA was granted, Mac asks for audio.
        assertEquals(camera, StreamServiceTypes.forStream(true, cameraGranted = true, microphoneGranted = false))
        assertEquals(camera or mic, StreamServiceTypes.forStream(true, cameraGranted = true, microphoneGranted = true))
    }

    @Test
    fun microphoneTypeOnlyWhenAudioRequested() {
        assertEquals(camera, StreamServiceTypes.forStream(false, cameraGranted = true, microphoneGranted = true))
    }

    @Test
    fun noTypesWithoutCameraPermissionOrAudio() {
        assertEquals(0, StreamServiceTypes.forStream(false, cameraGranted = false, microphoneGranted = true))
    }
}
