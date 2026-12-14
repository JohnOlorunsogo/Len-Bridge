//! LensBridge Continuity core: session state machine, Kalman clock domain mapper, and
//! demand/thermal/congestion ABR stream governor.

pub mod abr;
pub mod clock_sync;
pub mod session;

pub use abr::{ConsumerDemand, GovernorDecision, StreamAbrGovernor};
pub use clock_sync::KalmanClockSynchronizer;
pub use session::{ContinuitySessionMachine, SessionCommand, SessionPhase};

#[cfg(test)]
mod tests {
    use lensbridge_discovery::TransportCandidate;
    use lensbridge_proto::{ThermalStatus, TransportKind};

    use super::*;

    #[test]
    fn kalman_clock_sync_rejects_wifi_jitter_spikes_and_tracks_50ppm_drift_under_1ms() {
        let mut sync = KalmanClockSynchronizer::new(4_000_000);
        let base_mac_ns: u64 = 50_000_000_000;
        let base_android_ns: u64 = 900_000_000_000;
        let true_alpha = 1.000_050; // +50 ppm crystal drift
        let prop_delay_ns: u64 = 3_500_000; // 3.5 ms minimum Wi-Fi propagation delay

        let mut residuals_us = Vec::new();

        for i in 0..300u64 {
            let dt_android_ns = i * 16_666_667; // 60 fps
            let android_pts_ns = base_android_ns + dt_android_ns;
            let ideal_mac_ns =
                base_mac_ns + ((dt_android_ns as f64) * true_alpha) as u64 + prop_delay_ns;

            // Inject realistic Wi-Fi queueing spikes (0..18 ms positive skew, with ~25% near floor)
            let wifi_spike_ns = match i % 7 {
                0 | 3 => (i % 3) * 80_000, // ~0..0.16 ms clean packet
                1 => 4_200_000,
                2 => 11_500_000,
                4 => 2_100_000,
                5 => 16_800_000, // 16.8 ms burst spike!
                _ => 1_400_000,
            };
            let arrival_ns = ideal_mac_ns + wifi_spike_ns;

            sync.observe_one_way_packet(android_pts_ns, arrival_ns);
            let mapped_ns = sync.map_capture_pts_us_to_mac_ns(
                android_pts_ns / 1_000,
                arrival_ns,
                false,
            );

            // After 1 second of convergence (60 frames), check frame-to-frame interval accuracy!
            if i >= 60 {
                let target_playout_ns = ideal_mac_ns + 4_000_000;
                let err_us = (mapped_ns as i64 - target_playout_ns as i64).abs() as f64 / 1_000.0;
                residuals_us.push(err_us);
            }
        }

        let rms_us = (residuals_us.iter().map(|e| e * e).sum::<f64>()
            / (residuals_us.len() as f64))
            .sqrt();
        assert!(
            rms_us < 1_000.0,
            "Kalman clock sync RMS residual must be < 1000 us (1.0 ms), got {rms_us:.1} us"
        );
        let skew_ppm = sync.estimated_skew_ppm();
        assert!(
            (skew_ppm - 50.0).abs() < 25.0,
            "expected ~+50 ppm crystal skew estimate, got {skew_ppm:.1} ppm"
        );
    }

    #[test]
    fn kalman_clock_sync_preserves_monotonicity_across_wifi_to_usb_discontinuity() {
        let mut sync = KalmanClockSynchronizer::new(4_000_000);
        let base_mac_ns: u64 = 100_000_000_000;
        let base_android_ns: u64 = 500_000_000_000;

        let mut last_pts_ns = 0u64;

        // Phase 1: 60 frames over high-latency Wi-Fi (25 ms propagation delay).
        for i in 0..60u64 {
            let dt_ns = i * 16_666_667;
            let android_pts_ns = base_android_ns + dt_ns;
            let arrival_ns = base_mac_ns + dt_ns + 25_000_000;
            sync.observe_one_way_packet(android_pts_ns, arrival_ns);
            let mapped = sync.map_capture_pts_us_to_mac_ns(android_pts_ns / 1_000, arrival_ns, false);
            assert!(mapped > last_pts_ns, "frame {i} PTS must be strictly monotonic");
            last_pts_ns = mapped;
        }

        // Phase 2: Mid-call handover to low-latency USB (1 ms propagation delay) with discontinuity!
        // Arrival time at frame 60 is earlier than frame 59's mapped playout timestamp;
        // reset_for_discontinuity must NOT allow PTS to step backwards.
        for i in 60..120u64 {
            let dt_ns = i * 16_666_667;
            let android_pts_ns = base_android_ns + dt_ns;
            let arrival_ns = base_mac_ns + dt_ns + 1_000_000;
            let is_discontinuity = i == 60;
            if !is_discontinuity {
                sync.observe_one_way_packet(android_pts_ns, arrival_ns);
            }
            let mapped = sync.map_capture_pts_us_to_mac_ns(
                android_pts_ns / 1_000,
                arrival_ns,
                is_discontinuity,
            );
            assert!(
                mapped > last_pts_ns,
                "frame {i} PTS stepped backwards across discontinuity: {mapped} <= {last_pts_ns}"
            );
            last_pts_ns = mapped;
        }
    }

    #[test]
    fn abr_governor_steps_down_on_thermal_and_offloads_4k_to_metalfx() {
        let mut gov = StreamAbrGovernor::new(true);
        let demand_4k = ConsumerDemand {
            cmio_client_count: 1,
            companion_preview_open: false,
            requested_width: 3840,
            requested_height: 2160,
            requested_fps: 60,
            mac_metalfx_4k_upscale_enabled: true,
            mac_vt_super_res_1080p_enabled: true,
        };

        // 4K consumer request with MetalFX enabled captures 1080p60 on Android!
        let d1 = gov.evaluate(demand_4k, TransportKind::UsbAoa, ThermalStatus::None, 1_500, 0);
        assert!(d1.should_stream);
        assert_eq!((d1.capture_spec.width, d1.capture_spec.height), (1920, 1080));
        assert_eq!(d1.capture_spec.fps, 60);

        // Severe thermal status steps down to 720p30 (with Mac VT Super-Res upscaling to 1080p/4K)!
        let d2 = gov.evaluate(
            demand_4k,
            TransportKind::Wifi5ghz,
            ThermalStatus::Severe,
            8_000,
            0,
        );
        assert_eq!((d2.capture_spec.width, d2.capture_spec.height), (1280, 720));
        assert_eq!(d2.capture_spec.fps, 30);
        assert!(d2.capture_spec.target_bitrate_kbps <= 6_000);
    }

    #[test]
    fn session_machine_auto_wakes_on_cmio_demand_and_fails_over_usb_to_wifi() {
        let mut sm = ContinuitySessionMachine::new();
        sm.set_paired_device("redmi-note-13");

        let candidates = vec![
            TransportCandidate {
                device_id: "redmi-note-13".into(),
                device_name: "Redmi Note 13 Pro".into(),
                public_key_fingerprint: "cafebabe".into(),
                transport: TransportKind::UsbAoa,
                host_or_serial: "usb:2717:ff40".into(),
                control_port: 0,
                media_udp_port: 0,
                usb_ncm_hijacks_default_route: false,
                rssi_dbm: None,
            },
            TransportCandidate {
                device_id: "redmi-note-13".into(),
                device_name: "Redmi Note 13 Pro".into(),
                public_key_fingerprint: "cafebabe".into(),
                transport: TransportKind::Wifi5ghz,
                host_or_serial: "192.168.1.77".into(),
                control_port: 55501,
                media_udp_port: 55502,
                usb_ncm_hijacks_default_route: false,
                rssi_dbm: Some(-50),
            },
        ];

        assert_eq!(sm.phase(), SessionPhase::Idle);
        let cmds = sm.update_discovered_candidates(&candidates);
        assert!(cmds.is_empty());
        assert_eq!(sm.phase(), SessionPhase::Armed);

        // Zoom opens virtual camera (cmio_client_count = 1): auto-wake over USB AOA!
        let wake_cmds = sm.on_demand_changed(ConsumerDemand {
            cmio_client_count: 1,
            requested_width: 1920,
            requested_height: 1080,
            requested_fps: 60,
            ..ConsumerDemand::default()
        });
        assert!(matches!(
            wake_cmds.as_slice(),
            [SessionCommand::ConnectTransport(c)] if c.transport == TransportKind::UsbAoa
        ));
        assert_eq!(sm.phase(), SessionPhase::Negotiating);

        let start_cmds = sm.on_handshake_established();
        assert_eq!(sm.phase(), SessionPhase::StreamingUsb);
        assert!(matches!(
            start_cmds.as_slice(),
            [SessionCommand::SendStartStream(_)]
        ));

        // User unplugs USB-C cable mid-Zoom call -> seamless failover to 5 GHz Wi-Fi + instant IDR!
        let failover_cmds = sm.on_active_transport_disconnected();
        assert_eq!(sm.phase(), SessionPhase::FailoverHandover);
        assert!(matches!(
            failover_cmds.as_slice(),
            [SessionCommand::ConnectTransport(c)] if c.transport == TransportKind::Wifi5ghz
        ));

        let resume_cmds = sm.on_handshake_established();
        assert_eq!(sm.phase(), SessionPhase::StreamingWifi);
        assert_eq!(resume_cmds.len(), 2);
        assert!(matches!(
            resume_cmds[1],
            SessionCommand::SendRequestKeyframe("usb_to_wifi_failover")
        ));

        // Zoom closes camera -> return to 0 W Armed standby!
        let sleep_cmds = sm.on_demand_changed(ConsumerDemand::default());
        assert_eq!(sm.phase(), SessionPhase::Armed);
        assert!(matches!(
            sleep_cmds.as_slice(),
            [SessionCommand::SendStopStream { enter_armed_standby: true }]
        ));
    }
}
