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
