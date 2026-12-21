package com.tekskillz.lensbridge

import android.util.Log
import java.nio.ByteBuffer

/**
 * Offset-safe synchronous JNI media bridge into `rust/lensbridge-ffi/src/jni_media.rs`.
 *
 * Strict Zero-Dart Rule: Video Annex-B NAL buffers and 48 kHz PCM audio frames pass
 * directly from hardware `MediaCodec`/`AudioRecord` DirectByteBuffers into Rust
 * without ever crossing into the Dart VM heap.
 */
object NativeMediaBridge {
    private const val TAG = "LensBridgeJNI"

    val isLoaded: Boolean = try {
        System.loadLibrary("lensbridge_ffi")
        true
    } catch (err: UnsatisfiedLinkError) {
        Log.w(TAG, "liblensbridge_ffi.so not loaded yet: ${err.message}")
        false
    }

    /**
     * Synchronously reads `[offset .. offset + size]` from `MediaCodec`'s output
     * [directBuffer], converts Annex-B -> HVCC/AVCC, AEAD-encrypts, micro-paces,
     * and dispatches datagrams BEFORE Kotlin calls `releaseOutputBuffer(index, false)`.
     */
    @JvmStatic
    external fun nativeOnEncodedFrame(
        directBuffer: ByteBuffer,
        offset: Int,
        size: Int,
        sensorPtsNs: Long,
        flags: Int,
        codecIsHevc: Boolean,
        rotationQuadrant: Int,
        mirrorHorizontal: Boolean,
    ): Int

    /**
     * Reads 20 ms (`960` samples) of 48 kHz 16-bit signed PCM from [directBuffer]
     * starting at [byteOffset], Opus-encodes with in-band FEC, and transmits.
     */
    @JvmStatic
    external fun nativeOnAudioPcm16(
        directBuffer: ByteBuffer,
        byteOffset: Int,
        sampleCount: Int,
        capturePtsNs: Long,
    ): Int

    /**
     * Ends the Rust session with the Mac (stops UDP media, closes the control socket, returns
     * to idle) when the capture UI goes away.
     */
    @JvmStatic
    external fun nativeDisconnectSession()
}
