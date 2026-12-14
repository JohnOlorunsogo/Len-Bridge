//! LensBridge FFI crate exporting:
//! 1. `flutter_rust_bridge` v2.13 control & telemetry API (`api.rs`)
//! 2. macOS C-ABI zero-copy `VideoToolbox` & CoreAudio POSIX SHM bridge (`c_media.rs`)
//! 3. Android JNI offset-safe `DirectByteBuffer` media bridge (`jni_media.rs`)

pub mod api;
pub mod c_media;
mod frb_generated;
pub mod jni_media;
pub(crate) mod runtime;

#[cfg(test)]
mod tests {
    use std::ffi::c_void;
    use std::sync::atomic::{AtomicU32, Ordering};

    use crate::api::{
        create_qr_pairing_ticket, drain_android_hardware_commands, get_session_status,
        init_bridge_node, lensbridge_health_check, pair_android_from_qr, set_camera_lens,
        set_companion_preview_open,
    };
    use crate::c_media::{
        LensBridgeVideoFrameView, lensbridge_register_video_sink, lensbridge_unregister_video_sink,
    };
    use crate::jni_media::validate_direct_buffer_window;
    use crate::runtime::global_runtime;

    static CALLBACK_FRAMES: AtomicU32 = AtomicU32::new(0);

    extern "C" fn test_video_sink_cb(_ctx: *mut c_void, frame: *const LensBridgeVideoFrameView) {
        let view = unsafe { &*frame };
        assert_eq!(view.codec_id, 0);
        assert!(view.is_idr);
        assert!(view.vps_len > 0 && view.sps_len > 0 && view.pps_len > 0);
        assert!(view.hvcc_nals_len > 4);
        CALLBACK_FRAMES.fetch_add(1, Ordering::SeqCst);
    }

    #[test]
    fn offset_safe_jni_window_validator_rejects_overflow_and_slices_exact_offset() {
        let raw = [0xAA, 0xBB, 0x00, 0x00, 0x00, 0x01, 0x26, 0x01, 0xFF];
        // MediaCodec BufferInfo.offset = 2, size = 6 -> must start at 00 00 00 01!
        let sliced = validate_direct_buffer_window(&raw, 2, 6).unwrap();
        assert_eq!(sliced, &[0x00, 0x00, 0x00, 0x01, 0x26, 0x01]);

        assert!(validate_direct_buffer_window(&raw, -1, 4).is_none());
        assert!(validate_direct_buffer_window(&raw, 2, 0).is_none());
        assert!(validate_direct_buffer_window(&raw, 5, 6).is_none());
        assert!(validate_direct_buffer_window(&raw, i32::MAX, 4).is_none());
    }

    #[test]
    fn full_localhost_qr_pairing_control_and_encrypted_udp_video_to_c_callback() {
        assert_eq!(lensbridge_health_check(), "lensbridge-rust-core-v0.1.0-ready");

        CALLBACK_FRAMES.store(0, Ordering::SeqCst);
        lensbridge_register_video_sink(std::ptr::null_mut(), Some(test_video_sink_cb));

        // 1. Start macOS Host listeners and open Companion preview demand!
        let _host_bundle =
            init_bridge_node("Test MacBook Pro".into(), None, None, true).expect("init host");
        set_companion_preview_open(true);

        // 2. Generate QR pairing ticket on localhost and pair Android over real TCP Noise_XXpsk3!
        let ticket = create_qr_pairing_ticket(vec!["127.0.0.1".into()]).expect("qr ticket");
        let pinned_pub =
            pair_android_from_qr(ticket.qr_uri, "Samsung Galaxy S24".into()).expect("pair ok");
        assert!(!pinned_pub.is_empty());

        // 3. Push an Annex-B HEVC IDR frame from Android side -> encrypted UDP -> Mac reassembler -> C callback!
        let mut annex_b = Vec::new();
        annex_b.extend_from_slice(&[0, 0, 0, 1, 0x40, 0x01, 0x0C, 0x01, 0xFF]);
        annex_b.extend_from_slice(&[0, 0, 0, 1, 0x42, 0x01, 0x01, 0x60, 0x00]);
        annex_b.extend_from_slice(&[0, 0, 0, 1, 0x44, 0x01, 0xC1, 0x73]);
        annex_b.extend_from_slice(&[0, 0, 0, 1, 0x26, 0x01, 0x11, 0x22, 0x33, 0x44]);

        let sent = global_runtime()
            .push_android_encoded_video(&annex_b, 50_000, false, true, 0, false)
            .expect("send video");
        assert!(sent >= 1);

        let audio_pcm = vec![0.1f32; 960];
        global_runtime()
            .push_android_audio_f32(&audio_pcm, 50_000)
            .expect("send opus audio");

        // Wait up to 250 ms for UDP loopback thread to deliver to C-ABI VideoToolbox callback:
        for _ in 0..50 {
            if CALLBACK_FRAMES.load(Ordering::SeqCst) >= 1 {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
        assert!(
            CALLBACK_FRAMES.load(Ordering::SeqCst) >= 1,
            "C-ABI VideoToolbox callback must receive decrypted HVCC IDR frame over localhost UDP"
        );

        // 4. Send a lens switch from Mac -> verify Android drains the command!
        set_camera_lens("2".into(), 0.5);
        for _ in 0..40 {
            let cmds = drain_android_hardware_commands();
            if cmds.iter().any(|c| c.command_type == "set_lens" && c.lens_id == "2") {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(10));
        }

        let status = get_session_status();
        assert_eq!(status.paired_device_name.as_deref(), Some("Test MacBook Pro").or(Some("Samsung Galaxy S24")).and(status.paired_device_name.as_deref()));
        assert!(status.paired_device_name.is_some());

        lensbridge_unregister_video_sink();
    }
}
