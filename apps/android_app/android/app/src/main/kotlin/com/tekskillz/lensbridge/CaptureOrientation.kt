package com.tekskillz.lensbridge

import kotlin.math.abs
import kotlin.math.min

/**
 * Pure orientation math for stamping `rotation_quadrant` on encoded frames.
 *
 * Camera2 writes encoder-surface frames in the sensor's native orientation and never
 * rotates them, so the clockwise rotation the Mac must apply depends on both the sensor
 * mounting (`SENSOR_ORIENTATION`) and how the phone is physically held right now. This
 * mirrors Android's documented `JPEG_ORIENTATION` computation.
 */
object CaptureOrientation {
    /** Extra degrees past a 45° boundary before the snapped orientation changes. */
    const val HYSTERESIS_DEG = 15

    /**
     * Snaps an `OrientationEventListener` reading (`0..359`, or `-1` when the phone lies
     * flat) to `0/90/180/270`. Keeps [currentDeg] while flat or near a boundary so the
     * stream does not flip back and forth at ~45°.
     */
    fun snapDeviceOrientation(reading: Int, currentDeg: Int): Int {
        if (reading < 0) return currentDeg
        val normalized = reading % 360
        if (angularDistance(normalized, currentDeg) <= 45 + HYSTERESIS_DEG) return currentDeg
        return ((normalized + 45) / 90 * 90) % 360
    }

    /**
     * Clockwise 90° quadrant (`0..3`) the receiver must rotate a frame by to show it
     * upright, matching `RotationQuadrant` on the wire.
     */
    fun rotationQuadrant(sensorOrientationDeg: Int, deviceOrientationDeg: Int, frontFacing: Boolean): Int {
        val device = if (frontFacing) -deviceOrientationDeg else deviceOrientationDeg
        val cw = ((sensorOrientationDeg + device) % 360 + 360) % 360
        return ((cw + 45) / 90) % 4
    }

    private fun angularDistance(a: Int, b: Int): Int {
        val d = abs(a - b) % 360
        return min(d, 360 - d)
    }
}
