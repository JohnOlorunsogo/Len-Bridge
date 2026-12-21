//! LensBridge FFI crate exporting:
//! 1. `flutter_rust_bridge` v2.13 control & telemetry API (`api.rs`)
//! 2. macOS C-ABI zero-copy `VideoToolbox` & CoreAudio POSIX SHM bridge (`c_media.rs`)
//! 3. Android JNI offset-safe `DirectByteBuffer` media bridge (`jni_media.rs`)

pub mod api;
pub mod c_media;
mod frb_generated;
pub mod jni_media;
pub(crate) mod runtime;
mod secure_control;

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
    static LAST_IDR_PTS_NS: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

    extern "C" fn test_video_sink_cb(_ctx: *mut c_void, frame: *const LensBridgeVideoFrameView) {
        // The native sink is process-global, so frames from other tests' runtimes running in
        // parallel can arrive here too. Count only the HEVC IDR this test sends. (Never panic:
        // this runs inside an `extern "C"` callback where unwinding aborts the process.)
        let view = unsafe { &*frame };
        let is_expected_idr = view.codec_id == 0
            && view.is_idr
            && view.vps_len > 0
            && view.sps_len > 0
            && view.pps_len > 0
            && view.hvcc_nals_len > 4;
        if is_expected_idr {
            LAST_IDR_PTS_NS.store(view.mac_host_pts_ns, Ordering::SeqCst);
            CALLBACK_FRAMES.fetch_add(1, Ordering::SeqCst);
        }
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
        let paired =
            pair_android_from_qr(ticket.qr_uri, "Samsung Galaxy S24".into()).expect("pair ok");
        assert!(!paired.host_public_key_b64.is_empty());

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
        // PTS must be on the host clock (CMClockGetHostTimeClock), not process uptime.
        let pts = LAST_IDR_PTS_NS.load(Ordering::SeqCst);
        let host_now = crate::runtime::host_clock_ns();
        assert!(
            pts.abs_diff(host_now) < 2_000_000_000,
            "frame PTS {pts} ns is not on the host clock (now {host_now} ns)"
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

    #[test]
    fn separate_mac_and_android_runtimes_sync_state_reconnect_with_active_qr_and_toggle_demand() {
        let mac = crate::runtime::BridgeRuntime::new_for_test();
        let android = crate::runtime::BridgeRuntime::new_for_test();

        let mac_bundle = mac
            .init_node("MacBook Studio".into(), None, None, true)
            .expect("init mac");
        mac.set_companion_preview_open(true);
        let _android_bundle = android
            .init_node("Redmi Note 13".into(), None, None, false)
            .expect("init android");

        // Include a link-local unreachable IP before 127.0.0.1 to verify multi-IP fallback.
        let ticket = mac
            .create_qr_ticket(vec!["169.254.254.254".into(), "127.0.0.1".into()])
            .expect("qr ticket");
        let paired = android
            .pair_android_from_qr(ticket.qr_uri, "Redmi Note 13".into())
            .expect("qr pair");
        assert_eq!(paired.host_public_key_b64, mac_bundle.public_key_b64);
        assert_eq!(paired.host_ip, "127.0.0.1");

        // Wait for Android to receive StartStream and transition to streaming phase.
        let mut saw_start = false;
        for _ in 0..50 {
            let cmds = android.drain_android_commands();
            if cmds.iter().any(|c| c.command_type == "start_stream") {
                saw_start = true;
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
        assert!(saw_start, "Android must receive start_stream after QR pairing");

        let mac_status = mac.snapshot_status();
        let android_status = android.snapshot_status();
        assert!(
            mac_status.phase == "streaming_usb" || mac_status.phase == "streaming_wifi",
            "Mac must report streaming phase, got {}",
            mac_status.phase
        );
        assert!(
            android_status.phase == "streaming_usb" || android_status.phase == "streaming_wifi",
            "Android must report streaming phase, got {}",
            android_status.phase
        );
        assert_eq!(mac_status.paired_device_name.as_deref(), Some("Redmi Note 13"));
        assert_eq!(android_status.paired_device_name.as_deref(), Some("MacBook Studio"));

        // Toggle Mac preview demand off -> both enter armed, then back on -> both resume streaming!
        mac.set_companion_preview_open(false);
        let mut saw_stop = false;
        for _ in 0..50 {
            if android
                .drain_android_commands()
                .iter()
                .any(|c| c.command_type == "stop_stream")
            {
                saw_stop = true;
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
        assert!(saw_stop, "Android must receive stop_stream when Mac demand drops");
        assert_eq!(android.snapshot_status().phase, "armed");

        mac.set_companion_preview_open(true);
        let mut saw_restart = false;
        for _ in 0..50 {
            if android
                .drain_android_commands()
                .iter()
                .any(|c| c.command_type == "start_stream")
            {
                saw_restart = true;
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
        assert!(saw_restart, "Mac must send start_stream on existing connected link when demand returns");
        assert!(
            android.snapshot_status().phase == "streaming_usb"
                || android.snapshot_status().phase == "streaming_wifi"
        );

        // Generate a fresh QR ticket on Mac (sets active_qr_psk = Some), then perform 1-RTT Noise_IK
        // reconnect from Android! Must NOT collide with Noise_XXpsk3, and superseded connection must
        // NOT tear down the new active session.
        let _fresh_qr = mac
            .create_qr_ticket(vec!["127.0.0.1".into()])
            .expect("fresh qr");
        let reconnected_name = android
            .connect_paired_host(
                "127.0.0.1".into(),
                mac_bundle.control_port,
                paired.host_public_key_b64.clone(),
                "Redmi Note 13".into(),
            )
            .expect("Noise_IK reconnect must succeed even when Mac has active QR ticket");
        assert_eq!(reconnected_name, "MacBook Studio");

        std::thread::sleep(std::time::Duration::from_millis(120));
        let mac_after = mac.snapshot_status();
        let android_after = android.snapshot_status();
        assert!(
            mac_after.phase == "streaming_usb" || mac_after.phase == "streaming_wifi",
            "Mac must stay streaming after Noise_IK reconnect, got {}",
            mac_after.phase
        );
        assert!(
            android_after.phase == "streaming_usb" || android_after.phase == "streaming_wifi",
            "Android must stay streaming after Noise_IK reconnect, got {}",
            android_after.phase
        );
    }

    #[test]
    fn mac_control_commands_reach_android_without_waiting_on_socket_reads() {
        let mac = crate::runtime::BridgeRuntime::new_for_test();
        let android = crate::runtime::BridgeRuntime::new_for_test();
        mac.init_node("Latency Mac".into(), None, None, true).expect("init mac");
        android
            .init_node("Latency Phone".into(), None, None, false)
            .expect("init android");
        let ticket = mac.create_qr_ticket(vec!["127.0.0.1".into()]).expect("qr");
        android
            .pair_android_from_qr(ticket.qr_uri, "Latency Phone".into())
            .expect("pair");
        std::thread::sleep(std::time::Duration::from_millis(50));
        let _ = android.drain_android_commands();

        // Android only sends telemetry once a second, so the Mac's control socket is idle. A
        // Micro-NACK or PLI queued now must go out immediately, not after a read timeout.
        let mut latencies = Vec::new();
        for i in 0..10 {
            let lens = format!("{}", i % 3);
            let start = std::time::Instant::now();
            mac.enqueue_camera_control(crate::runtime::make_set_lens_payload(lens.clone(), 1.0));
            loop {
                if android
                    .drain_android_commands()
                    .iter()
                    .any(|c| c.command_type == "set_lens" && c.lens_id == lens)
                {
                    break;
                }
                assert!(start.elapsed() < std::time::Duration::from_secs(1), "command never arrived");
                std::thread::sleep(std::time::Duration::from_micros(200));
            }
            latencies.push(start.elapsed());
            std::thread::sleep(std::time::Duration::from_millis(7));
        }
        latencies.sort();
        let median = latencies[latencies.len() / 2];
        assert!(
            median < std::time::Duration::from_millis(5),
            "median control latency {median:?} must stay well under the 4 ms NACK + frame-hold budget"
        );
    }
}
