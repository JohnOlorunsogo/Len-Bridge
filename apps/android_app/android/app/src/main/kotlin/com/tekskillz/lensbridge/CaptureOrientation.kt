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

    /**
     * Orientation the user pinned the stream to from the phone app.
     *
     * [AUTO] follows the orientation sensor. [LANDSCAPE] and [PORTRAIT] ignore it, for mounts
     * where the sensor reads wrong (a phone lying flat, or standing on a tripod head that
     * tilts past 45°).
     */
    enum class Lock {
        AUTO,
        LANDSCAPE,
        PORTRAIT;

        companion object {
            fun fromWire(value: String?): Lock =
                when (value) {
                    "landscape" -> LANDSCAPE
                    "portrait" -> PORTRAIT
                    else -> AUTO
                }
        }
    }

    /**
     * Device orientation to stamp frames with. A lock keeps the side the phone is nearest to
     * (landscape-left vs landscape-right), defaulting to top-of-phone-left for a lid mount.
     */
    fun effectiveDeviceOrientation(sensedDeg: Int, lock: Lock): Int =
        when (lock) {
            Lock.AUTO -> sensedDeg
            Lock.LANDSCAPE -> if (sensedDeg == 90) 90 else 270
            Lock.PORTRAIT -> if (sensedDeg == 180) 180 else 0
        }

    /**
     * Quadrant stamped on each frame: the upright rotation for the (possibly locked) pose,
     * plus the user's extra clockwise quarter turns from the Rotate button.
     */
    fun streamQuadrant(
        sensorOrientationDeg: Int,
        sensedDeviceDeg: Int,
        frontFacing: Boolean,
        lock: Lock,
        extraQuarterTurns: Int,
    ): Int {
        val base = rotationQuadrant(
            sensorOrientationDeg,
            effectiveDeviceOrientation(sensedDeviceDeg, lock),
            frontFacing,
        )
        return Math.floorMod(base + extraQuarterTurns, 4)
    }

    private fun angularDistance(a: Int, b: Int): Int {
        val d = abs(a - b) % 360
        return min(d, 360 - d)
    }
}
