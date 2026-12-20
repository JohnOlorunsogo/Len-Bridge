package com.tekskillz.lensbridge

/** Timestamp selection for encoder buffers that carry no frame of their own. */
object EncoderTimestamps {
    /**
     * PTS (ns) for codec-config buffers from `onOutputFormatChanged`, which have no
     * `BufferInfo`. Uses the last encoded frame's PTS when there is one; otherwise "now" in
     * the camera's timestamp clock (`SENSOR_INFO_TIMESTAMP_SOURCE`): `elapsedRealtimeNanos`
     * for `REALTIME`, `System.nanoTime` (monotonic) for `UNKNOWN`. Never 0, which would sit
     * far from every real frame's PTS.
     */
    fun configPtsNs(
        lastOutputPtsNs: Long,
        timestampSourceRealtime: Boolean,
        elapsedRealtimeNs: Long,
        monotonicNs: Long,
    ): Long = when {
        lastOutputPtsNs > 0L -> lastOutputPtsNs
        timestampSourceRealtime -> elapsedRealtimeNs
        else -> monotonicNs
    }
}
