package com.tekskillz.lensbridge

import android.content.pm.ServiceInfo

/**
 * Foreground-service types `CameraStreamService` may declare.
 *
 * On Android 14+ (`targetSdk >= 34`) declaring `FOREGROUND_SERVICE_TYPE_MICROPHONE` without a
 * granted `RECORD_AUDIO` (or `CAMERA` without `CAMERA`) throws `SecurityException` from
 * `startForeground`, crashing the app. Only request types whose permission is held.
 */
object StreamServiceTypes {
    /** Returns the type bitmask, or `0` when the service must not run in the foreground. */
    fun forStream(
        includeMicrophone: Boolean,
        cameraGranted: Boolean,
        microphoneGranted: Boolean,
    ): Int {
        var types = 0
        if (cameraGranted) types = types or ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA
        if (includeMicrophone && microphoneGranted) {
            types = types or ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
        }
        return types
    }
}
