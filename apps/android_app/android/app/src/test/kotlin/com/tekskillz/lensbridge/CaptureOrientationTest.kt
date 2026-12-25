package com.tekskillz.lensbridge

import org.junit.Assert.assertEquals
import org.junit.Test

class CaptureOrientationTest {
    @Test
    fun rearSensorAt90NeedsRotationOnlyWhenHeldPortrait() {
        // Typical Samsung/Redmi rear sensor (SENSOR_ORIENTATION = 90).
        assertEquals(1, CaptureOrientation.rotationQuadrant(90, 0, frontFacing = false))
        // Landscape lid mount, top of phone to the left: frames are already upright.
        assertEquals(0, CaptureOrientation.rotationQuadrant(90, 270, frontFacing = false))
        // Landscape the other way round: upside down.
        assertEquals(2, CaptureOrientation.rotationQuadrant(90, 90, frontFacing = false))
        assertEquals(3, CaptureOrientation.rotationQuadrant(90, 180, frontFacing = false))
    }

    @Test
    fun frontSensorRotatesAgainstDeviceOrientation() {
        assertEquals(3, CaptureOrientation.rotationQuadrant(270, 0, frontFacing = true))
        assertEquals(0, CaptureOrientation.rotationQuadrant(270, 270, frontFacing = true))
        assertEquals(2, CaptureOrientation.rotationQuadrant(270, 90, frontFacing = true))
    }

    @Test
    fun landscapeLockStreamsUprightLandscapeWhateverTheSensorSays() {
        val lock = CaptureOrientation.Lock.LANDSCAPE
        // Sensor thinks the phone is upright (or it lies flat and kept 0): stream as if it is
        // mounted top-left, i.e. raw landscape sensor frames.
        assertEquals(0, CaptureOrientation.streamQuadrant(90, 0, false, lock, 0))
        // Mounted top-right: keep that side rather than flipping it upside down.
        assertEquals(2, CaptureOrientation.streamQuadrant(90, 90, false, lock, 0))
    }

    @Test
    fun portraitLockIgnoresALandscapeReading() {
        val lock = CaptureOrientation.Lock.PORTRAIT
        assertEquals(1, CaptureOrientation.streamQuadrant(90, 270, false, lock, 0))
        assertEquals(3, CaptureOrientation.streamQuadrant(90, 180, false, lock, 0))
    }

    @Test
    fun rotateAddsClockwiseQuarterTurnsOnTopOfAuto() {
        val auto = CaptureOrientation.Lock.AUTO
        assertEquals(1, CaptureOrientation.streamQuadrant(90, 270, false, auto, 1))
        assertEquals(3, CaptureOrientation.streamQuadrant(90, 270, false, auto, 3))
        // Wraps, and tolerates out-of-range input.
        assertEquals(0, CaptureOrientation.streamQuadrant(90, 0, false, auto, 3))
        assertEquals(3, CaptureOrientation.streamQuadrant(90, 270, false, auto, -1))
    }

    @Test
    fun lockParsesFromTheChannelAndDefaultsToAuto() {
        assertEquals(CaptureOrientation.Lock.LANDSCAPE, CaptureOrientation.Lock.fromWire("landscape"))
        assertEquals(CaptureOrientation.Lock.PORTRAIT, CaptureOrientation.Lock.fromWire("portrait"))
        assertEquals(CaptureOrientation.Lock.AUTO, CaptureOrientation.Lock.fromWire(null))
        assertEquals(CaptureOrientation.Lock.AUTO, CaptureOrientation.Lock.fromWire("sideways"))
    }

    @Test
    fun snapKeepsOrientationWhileFlatOrNearBoundary() {
        // Lying flat reports ORIENTATION_UNKNOWN (-1): keep the last pose.
        assertEquals(270, CaptureOrientation.snapDeviceOrientation(-1, 270))
        // 50° from 0 is inside the 45° + 15° hysteresis band: stay at 0.
        assertEquals(0, CaptureOrientation.snapDeviceOrientation(50, 0))
        assertEquals(0, CaptureOrientation.snapDeviceOrientation(310, 0))
        // Clearly past the band: switch.
        assertEquals(90, CaptureOrientation.snapDeviceOrientation(75, 0))
        assertEquals(270, CaptureOrientation.snapDeviceOrientation(280, 0))
        // Wraps around 360 correctly.
        assertEquals(0, CaptureOrientation.snapDeviceOrientation(355, 270))
    }
}
