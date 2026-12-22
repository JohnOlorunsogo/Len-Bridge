//! macOS C-ABI native media callbacks (`VideoToolbox` frame delivery, DAL demand notifications,
//! and POSIX `/lensbridge_audio_v1` shared-memory audio output).

use std::ffi::c_void;
use std::ptr;
use std::sync::{Mutex, OnceLock};

#[cfg(all(unix, not(target_os = "android")))]
use lensbridge_transport::audio::{POSIX_AUDIO_SHM_NAME, PosixAudioShmWriter};
use lensbridge_transport::bitstream::UnpackedVideoAccessUnit;
use lensbridge_transport::header::{RotationQuadrant, WireCodecId};

use crate::runtime::global_runtime;

/// C-ABI zero-copy view of a reassembled HVCC/AVCC video frame delivered to Swift `VideoToolbox`.
#[repr(C)]
pub struct LensBridgeVideoFrameView {
    pub codec_id: u32,
    pub frame_id: u32,
    pub mac_host_pts_ns: u64,
    pub rotation_quadrant: u8,
    pub is_idr: bool,
    pub mirror_horizontal: bool,
    pub vps_ptr: *const u8,
    pub vps_len: usize,
    pub sps_ptr: *const u8,
    pub sps_len: usize,
    pub pps_ptr: *const u8,
    pub pps_len: usize,
    pub hvcc_nals_ptr: *const u8,
    pub hvcc_nals_len: usize,
}

/// Function pointer registered by Swift `VideoToolboxDecoder`.
pub type LensBridgeVideoFrameCallback =
    extern "C" fn(user_context: *mut c_void, frame: *const LensBridgeVideoFrameView);

#[derive(Clone, Copy)]
struct RegisteredVideoSink {
    user_context: usize,
    callback: LensBridgeVideoFrameCallback,
}

fn video_sink_slot() -> &'static Mutex<Option<RegisteredVideoSink>> {
    static SLOT: OnceLock<Mutex<Option<RegisteredVideoSink>>> = OnceLock::new();
    SLOT.get_or_init(|| Mutex::new(None))
}

#[cfg(all(unix, not(target_os = "android")))]
fn audio_shm_slot() -> &'static Mutex<Option<PosixAudioShmWriter>> {
    static SHM: OnceLock<Mutex<Option<PosixAudioShmWriter>>> = OnceLock::new();
    SHM.get_or_init(|| Mutex::new(None))
}

/// Invokes the registered Swift `VideoToolbox` callback synchronously with zero heap copies.
pub(crate) fn dispatch_video_frame_to_native_sink(
    codec: WireCodecId,
    frame_id: u32,
    mac_host_pts_ns: u64,
    rotation: RotationQuadrant,
    mirror_horizontal: bool,
    unpacked: &UnpackedVideoAccessUnit<'_>,
) {
    let sink_opt = *video_sink_slot().lock().expect("video sink mutex");
    let Some(sink) = sink_opt else {
        return;
    };

    let (vps_ptr, vps_len, sps_ptr, sps_len, pps_ptr, pps_len) =
        if let Some(ref ps) = unpacked.parameter_sets {
            let (vp, vl) = ps
                .vps
                .as_ref()
                .map_or((ptr::null(), 0), |v| (v.as_ptr(), v.len()));
            (
                vp,
                vl,
                ps.sps.as_ptr(),
                ps.sps.len(),
                ps.pps.as_ptr(),
                ps.pps.len(),
            )
        } else {
            (ptr::null(), 0, ptr::null(), 0, ptr::null(), 0)
        };

    let (nals_ptr, nals_len) = if unpacked.length_prefixed_nals.is_empty() {
        (ptr::null(), 0)
    } else {
        (
            unpacked.length_prefixed_nals.as_ptr(),
            unpacked.length_prefixed_nals.len(),
        )
    };

    let view = LensBridgeVideoFrameView {
        codec_id: match codec {
            WireCodecId::Hevc => 0,
            _ => 1,
        },
        frame_id,
        mac_host_pts_ns,
        rotation_quadrant: rotation as u8,
        is_idr: unpacked.is_idr,
        mirror_horizontal,
        vps_ptr,
        vps_len,
        sps_ptr,
        sps_len,
        pps_ptr,
        pps_len,
        hvcc_nals_ptr: nals_ptr,
        hvcc_nals_len: nals_len,
    };

    (sink.callback)(sink.user_context as *mut c_void, &view);
}

/// Writes decoded 48 kHz float32 audio samples into `/lensbridge_audio_v1` if initialized.
pub(crate) fn write_decoded_audio_to_shm(interleaved_pcm: &[f32], host_time_ns: u64) {
    #[cfg(all(unix, not(target_os = "android")))]
    {
        let mut guard = audio_shm_slot().lock().expect("audio shm mutex");
        if let Some(ref mut writer) = *guard {
            writer.write_frames(interleaved_pcm, host_time_ns);
        }
    }
    #[cfg(not(all(unix, not(target_os = "android"))))]
    {
        let _ = (interleaved_pcm, host_time_ns);
    }
}

/// Tells the virtual microphone whether live audio is flowing (it plays silence when not).
pub(crate) fn set_audio_shm_stream_active(active: bool) {
    #[cfg(all(unix, not(target_os = "android")))]
    {
        let mut guard = audio_shm_slot().lock().expect("audio shm mutex");
        if let Some(ref mut writer) = *guard {
            writer.set_stream_active(active);
        }
    }
    #[cfg(not(all(unix, not(target_os = "android"))))]
    {
        let _ = active;
    }
}

/// Registers the macOS Swift `VideoToolbox` sink callback.
#[unsafe(no_mangle)]
pub extern "C" fn lensbridge_register_video_sink(
    user_context: *mut c_void,
    callback: Option<LensBridgeVideoFrameCallback>,
) {
    let mut guard = video_sink_slot().lock().expect("video sink mutex");
    *guard = callback.map(|cb| RegisteredVideoSink {
        user_context: user_context as usize,
        callback: cb,
    });
}

/// Unregisters the macOS Swift `VideoToolbox` sink callback.
#[unsafe(no_mangle)]
pub extern "C" fn lensbridge_unregister_video_sink() {
    let mut guard = video_sink_slot().lock().expect("video sink mutex");
    *guard = None;
}

/// Notifies the Rust Demand Governor when `CMIOExtension` reports a change in `4cc_clnt_glob_0000`
/// or `4cc_fmti_glob_0000` consumer stream demand.
#[unsafe(no_mangle)]
pub extern "C" fn lensbridge_notify_dal_demand(
    active_client_count: u32,
    requested_width: u32,
    requested_height: u32,
    requested_fps: u32,
) {
    global_runtime().update_cmio_dal_demand(
        active_client_count,
        requested_width,
        requested_height,
        requested_fps,
    );
}

/// Opens/creates POSIX shared memory `/lensbridge_audio_v1` (`0644`) for CoreAudio virtual mic output.
#[unsafe(no_mangle)]
pub extern "C" fn lensbridge_init_audio_shm(channels: u32) -> i32 {
    #[cfg(all(unix, not(target_os = "android")))]
    {
        match PosixAudioShmWriter::create_with_name(POSIX_AUDIO_SHM_NAME, channels as usize, false)
        {
            Ok(writer) => {
                let mut guard = audio_shm_slot().lock().expect("audio shm mutex");
                *guard = Some(writer);
                0
            }
            Err(_) => -1,
        }
    }
    #[cfg(not(all(unix, not(target_os = "android"))))]
    {
        let _ = channels;
        -1
    }
}

/// Writes float32 PCM samples directly into POSIX `/lensbridge_audio_v1`.
#[unsafe(no_mangle)]
pub extern "C" fn lensbridge_write_audio_shm(
    interleaved_pcm: *const f32,
    sample_count: usize,
    host_time_ns: u64,
) -> i32 {
    if interleaved_pcm.is_null() || sample_count == 0 {
        return -1;
    }
    let slice = unsafe { std::slice::from_raw_parts(interleaved_pcm, sample_count) };
    write_decoded_audio_to_shm(slice, host_time_ns);
    0
}
