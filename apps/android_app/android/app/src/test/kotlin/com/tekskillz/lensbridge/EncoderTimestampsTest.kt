package com.tekskillz.lensbridge

import org.junit.Assert.assertEquals
import org.junit.Test

class EncoderTimestampsTest {
    @Test
    fun configBufferReusesLastFramePts() {
        assertEquals(7_000_000L, EncoderTimestamps.configPtsNs(7_000_000L, true, 9L, 8L))
    }

    @Test
    fun configBufferBeforeFirstFrameUsesCameraClock() {
        assertEquals(9L, EncoderTimestamps.configPtsNs(0L, timestampSourceRealtime = true, elapsedRealtimeNs = 9L, monotonicNs = 8L))
        assertEquals(8L, EncoderTimestamps.configPtsNs(0L, timestampSourceRealtime = false, elapsedRealtimeNs = 9L, monotonicNs = 8L))
    }
}
