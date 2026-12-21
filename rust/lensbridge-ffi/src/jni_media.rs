//! Android JNI zero-copy media entrypoints (`com.tekskillz.lensbridge.NativeMediaBridge`).
//!
//! CRITICAL OFFSET RULE:
//! Android `MediaCodec.getOutputBuffer(index)` returns a `DirectByteBuffer` whose base address
//! starts at `0`, while valid NAL bytes begin at `BufferInfo.offset` for `BufferInfo.size` bytes.
//! Reading from `base_ptr` without `.add(offset as usize)` corrupts frames on Qualcomm/Exynos/MTK!

#[cfg(target_os = "android")]
mod android_jni {
    use jni::JNIEnv;
    use jni::objects::{JByteBuffer, JClass};
    use jni::sys::{jboolean, jint, jlong};

    use crate::runtime::global_runtime;

    /// `MediaCodec.BUFFER_FLAG_CODEC_CONFIG` (`2`).
    const BUFFER_FLAG_CODEC_CONFIG: i32 = 2;

    /// Synchronously reads `[offset .. offset + size]` from `MediaCodec`'s `DirectByteBuffer`,
    /// converts Annex-B -> HVCC/AVCC, AEAD-encrypts, micro-paces, and queues/sends datagrams
    /// BEFORE Kotlin calls `releaseOutputBuffer(index, false)`.
    #[unsafe(no_mangle)]
    pub extern "system" fn Java_com_tekskillz_lensbridge_NativeMediaBridge_nativeOnEncodedFrame(
        env: JNIEnv<'_>,
        _class: JClass<'_>,
        direct_buffer: JByteBuffer<'_>,
        offset: jint,
        size: jint,
        sensor_pts_ns: jlong,
        flags: jint,
        codec_is_hevc: jboolean,
        rotation_quadrant: jint,
        mirror_horizontal: jboolean,
    ) -> jint {
        if offset < 0 || size <= 0 {
            return -1;
        }
        let Ok(base_ptr) = env.get_direct_buffer_address(&direct_buffer) else {
            return -2;
        };
        let Ok(capacity) = env.get_direct_buffer_capacity(&direct_buffer) else {
            return -3;
        };

        let off = offset as usize;
        let len = size as usize;
        let Some(end) = off.checked_add(len) else {
            return -4;
        };
        if end > capacity {
            return -5;
        }

        let annex_b = unsafe { std::slice::from_raw_parts(base_ptr.add(off), len) };
        let capture_pts_us = (sensor_pts_ns.max(0) as u64) / 1_000;
        let is_config = (flags & BUFFER_FLAG_CODEC_CONFIG) != 0;

        match global_runtime().push_android_encoded_video(
            annex_b,
            capture_pts_us,
            is_config,
            codec_is_hevc != 0,
            (rotation_quadrant & 0x03) as u8,
            mirror_horizontal != 0,
        ) {
            Ok(sent_pkts) => sent_pkts as jint,
            Err(_) => -6,
        }
    }

    /// Ends the session with the Mac when the Android capture UI is destroyed: stops UDP media,
    /// returns the runtime to idle and closes the control socket.
    #[unsafe(no_mangle)]
    pub extern "system" fn Java_com_tekskillz_lensbridge_NativeMediaBridge_nativeDisconnectSession(
        _env: JNIEnv<'_>,
        _class: JClass<'_>,
    ) {
        global_runtime().disconnect_peer();
    }

    /// Reads 20 ms (`960` samples/ch) of 16-bit signed PCM captured by low-latency Android audio,
    /// converts to float, Opus-encodes (`48 kHz` + in-band FEC), and transmits over UDP/USB.
    #[unsafe(no_mangle)]
    pub extern "system" fn Java_com_tekskillz_lensbridge_NativeMediaBridge_nativeOnAudioPcm16(
        env: JNIEnv<'_>,
        _class: JClass<'_>,
        direct_buffer: JByteBuffer<'_>,
        byte_offset: jint,
        sample_count: jint,
        capture_pts_ns: jlong,
    ) -> jint {
        if byte_offset < 0 || sample_count <= 0 {
            return -1;
        }
        let Ok(base_ptr) = env.get_direct_buffer_address(&direct_buffer) else {
            return -2;
        };
        let Ok(capacity) = env.get_direct_buffer_capacity(&direct_buffer) else {
            return -3;
        };

        let off = byte_offset as usize;
        let byte_len = (sample_count as usize).saturating_mul(2);
        let Some(end) = off.checked_add(byte_len) else {
            return -4;
        };
        if end > capacity {
            return -5;
        }

        let raw_bytes = unsafe { std::slice::from_raw_parts(base_ptr.add(off), byte_len) };
        let mut pcm_f32 = Vec::with_capacity(sample_count as usize);
        for pair in raw_bytes.chunks_exact(2) {
            let s16 = i16::from_le_bytes([pair[0], pair[1]]);
            pcm_f32.push((s16 as f32) / 32768.0);
        }
        let pts_us = (capture_pts_ns.max(0) as u64) / 1_000;
        match global_runtime().push_android_audio_f32(&pcm_f32, pts_us) {
            Ok(_) => 0,
            Err(_) => -6,
        }
    }
}

/// Portable slice validator exercised by unit tests on macOS and CI to verify the JNI bounds
/// arithmetic (`off.checked_add(len) <= capacity`).
pub fn validate_direct_buffer_window(
    buffer: &[u8],
    offset: i32,
    size: i32,
) -> Option<&[u8]> {
    if offset < 0 || size <= 0 {
        return None;
    }
    let off = offset as usize;
    let len = size as usize;
    let end = off.checked_add(len)?;
    if end > buffer.len() {
        return None;
    }
    Some(&buffer[off..end])
}
