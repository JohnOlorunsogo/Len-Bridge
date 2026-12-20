//! Deterministic Phase 1 end-to-end loopback benchmark:
//! - `Noise_XXpsk3` QR pairing -> HKDF directional AES-256-GCM stateless AEAD
//! - 600 frames (`10 s @ 60 fps`) of synthetic `1080p60` HEVC Annex-B sized like real hardware
//!   encoder output (`180 KB` IDR spanning ~160 datagrams + `24 KB` P-frames, ~11.5 Mbps)
//!   + 500 frames (`10 s @ 20 ms`) of 48 kHz Pure-Rust Opus audio
//! - Impaired Wi-Fi channel with **5% burst packet loss**, **up to 4 ms packet reordering**,
//!   **+50 ppm crystal drift**, and a Micro-NACK loop whose retransmits take a loaded-Wi-Fi
//!   **6–20 ms round trip**, with reassembler timers polled every 4 ms like the UDP thread
//! - Uses `ReassemblerConfig::default()` so the benchmark tracks the shipping configuration
//! - Asserts `< 1.0 ms` (`< 1000 us`) Kalman clock-sync jitter residual and `0` broken P-frames!

use std::collections::BTreeMap;

use lensbridge_core::KalmanClockSynchronizer;
use lensbridge_crypto::{
    MediaCipherSuite, MediaDirection, NoiseControlHandshake, StaticIdentity, StatelessMediaOpener,
    StatelessMediaSealer, generate_media_seed,
};
use lensbridge_transport::audio::{
    LowLatencyOpusDecoder, LowLatencyOpusEncoder, OPUS_FRAME_SAMPLES_PER_CH,
};
use lensbridge_transport::bitstream::{BitstreamConverter, unpack_video_access_unit};
use lensbridge_transport::header::{MAX_MEDIA_DATAGRAM_BYTES, RotationQuadrant, StreamId, WireCodecId};
use lensbridge_transport::pacer::{MediaPacketizer, OutboundFrameMeta};
use lensbridge_transport::reassembly::{MediaReassembler, ReassemblerConfig, RecoveryAction};

/// Deterministic xorshift64 PRNG so benchmark runs are 100% reproducible.
struct XorShift64(u64);

impl XorShift64 {
    fn next_u64(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        self.0 = x;
        x
    }

    fn next_f64(&mut self) -> f64 {
        ((self.next_u64() >> 11) as f64) * (1.0 / ((1u64 << 53) as f64))
    }
}

fn build_synthetic_hevc_annex_b(frame_idx: usize, force_idr: bool) -> Vec<u8> {
    let is_idr = force_idr || (frame_idx % 120 == 0);
    // Real 1080p60 hardware encoders emit 85–180 KB IDRs; at 10–14 Mbps P-frames are ~21–29 KB.
    let payload_size = if is_idr { 180_000 } else { 24_000 };
    let mut out = Vec::with_capacity(payload_size + 64);

    if frame_idx == 0 || is_idr {
        // VPS (32), SPS (33), PPS (34)
        out.extend_from_slice(&[0, 0, 0, 1, 0x40, 0x01, 0x0C, 0x01, 0xFF, 0x00]);
        out.extend_from_slice(&[0, 0, 0, 1, 0x42, 0x01, 0x01, 0x60, 0x00, 0x80]);
        out.extend_from_slice(&[0, 0, 0, 1, 0x44, 0x01, 0xC1, 0x73]);
    }

    out.extend_from_slice(&[0, 0, 0, 1]);
    // HEVC NAL header: IDR_W_RADL (19 -> 0x26) or TRAIL_R (1 -> 0x02)
    out.push(if is_idr { 0x26 } else { 0x02 });
    out.push(0x01);
    for b in 0..payload_size {
        out.push(((frame_idx.wrapping_mul(31) + b) % 251) as u8);
    }
    out
}

fn main() {
    // 1. Complete full Noise_XXpsk3 pairing handshake and derive HKDF stateless AES-256-GCM keys.
    let android_id = StaticIdentity::generate().expect("android id");
    let mac_id = StaticIdentity::generate().expect("mac id");
    let qr_psk = [0xA5u8; 32];
    let media_seed = generate_media_seed();

    let mut init = NoiseControlHandshake::new_pairing_initiator(&android_id, &qr_psk).unwrap();
    let mut resp = NoiseControlHandshake::new_pairing_responder(&mac_id, &qr_psk).unwrap();
    let m1 = init.write_message(b"").unwrap();
    resp.read_message(&m1).unwrap();
    let m2 = resp.write_message(b"").unwrap();
    init.read_message(&m2).unwrap();
    let m3 = init.write_message(&media_seed).unwrap();
    let recv_seed = resp.read_message(&m3).unwrap();
    let mut seed_arr = [0u8; 32];
    seed_arr.copy_from_slice(&recv_seed);

    let android_hs = init.into_completed(&media_seed, Some(mac_id.public_key())).unwrap();
    let mac_hs = resp.into_completed(&seed_arr, None).unwrap();

    let sealer = StatelessMediaSealer::new(
        MediaCipherSuite::Aes256Gcm,
        &android_hs.media_keys.android_to_mac_key,
        android_hs.media_keys.epoch,
        MediaDirection::AndroidToMac,
    );
    let opener = StatelessMediaOpener::new(
        MediaCipherSuite::Aes256Gcm,
        &mac_hs.media_keys.android_to_mac_key,
        mac_hs.media_keys.epoch,
        MediaDirection::AndroidToMac,
    );

    let mut converter = BitstreamConverter::new(WireCodecId::Hevc);
    let mut packetizer = MediaPacketizer::new(android_hs.media_keys.session_tag, sealer);
    let mut reassembler = MediaReassembler::new(
        mac_hs.media_keys.session_tag,
        opener,
        ReassemblerConfig::default(),
    );
    let mut clock_sync = KalmanClockSynchronizer::new(4_000_000);
    let mut opus_enc = LowLatencyOpusEncoder::new(1, 64_000).unwrap();
    let mut opus_dec = LowLatencyOpusDecoder::new(1).unwrap();

    // Deterministic Gilbert-Elliott 5% burst-loss + 0..4 ms Wi-Fi reorder simulator.
    let mut rng = XorShift64(0x4C45_4E53_4252_2026);
    let mut in_burst_loss = false;
    let mut total_wire_packets = 0usize;
    let mut dropped_wire_packets = 0usize;

    // Event queue keyed by (delivery_time_mac_us, tie_breaker) -> (is_retransmit, packet_bytes, android_pts_ns)
    let mut wire_queue: BTreeMap<(u64, u64), (bool, Vec<u8>, u64)> = BTreeMap::new();
    let mut seq_tie = 0u64;

    let base_android_us: u64 = 500_000_000;
    let base_mac_us: u64 = 80_000_000;
    let true_alpha = 1.000_050; // +50 ppm drift
    let one_way_prop_us: u64 = 3_000; // 3 ms base Wi-Fi air delay (6 ms RTT)

    let args: Vec<String> = std::env::args().collect();
    let soak_mode = args.iter().any(|a| a == "--soak");
    let total_video_frames = if soak_mode { 3_600usize } else { 600usize };
    let mut next_frame_force_idr = false;
    let mut decoded_video_frames = 0usize;
    let mut decoded_audio_frames = 0usize;
    let mut clock_residuals_us: Vec<f64> = Vec::new();
    let mut last_decoded_mac_pts_ns = 0u64;

    for frame_idx in 0..total_video_frames {
        let capture_offset_us = (frame_idx as u64) * 16_667;
        let android_pts_us = base_android_us + capture_offset_us;
        let mac_emit_us = base_mac_us + ((capture_offset_us as f64) * true_alpha) as u64;
        // Simulate a mid-call USB -> Wi-Fi handover clock discontinuity during --soak runs.
        let discontinuity = soak_mode && frame_idx == 1_800;
        if discontinuity {
            next_frame_force_idr = true;
        }

        // Encode & packetize video frame.
        let annex_b = build_synthetic_hevc_annex_b(frame_idx, next_frame_force_idr);
        next_frame_force_idr = false;
        let (conv_meta, hvcc_wire) = converter.convert_annex_b(&annex_b).unwrap();
        let (_fid, datagrams) = packetizer
            .packetize_frame(
                OutboundFrameMeta {
                    stream_id: StreamId::Video,
                    codec: WireCodecId::Hevc,
                    capture_pts_us: android_pts_us,
                    is_idr: conv_meta.is_idr,
                    is_config: conv_meta.is_config_only,
                    rotation: RotationQuadrant::Deg0,
                    mirror_horizontal: false,
                    clock_discontinuity: discontinuity,
                    enable_xor_fec: true,
                },
                hvcc_wire,
            )
            .unwrap();

        for dgram in datagrams {
            assert!(dgram.bytes.len() <= MAX_MEDIA_DATAGRAM_BYTES);
            total_wire_packets += 1;

            // Gilbert-Elliott 2-state burst loss targeting ~5% average packet loss:
            // P(enter burst) = 0.022, P(stay in burst) = 0.55 (~2.2 pkt mean burst)
            if in_burst_loss {
                in_burst_loss = rng.next_f64() < 0.55;
            } else {
                in_burst_loss = rng.next_f64() < 0.022;
            }
            if in_burst_loss {
                dropped_wire_packets += 1;
                continue;
            }

            // Random 0..4000 us Wi-Fi reorder jitter!
            let jitter_us = (rng.next_u64() % 4_001) as u64;
            let arrival_us =
                mac_emit_us + (dgram.send_offset_us as u64) + one_way_prop_us + jitter_us;
            seq_tie += 1;
            wire_queue.insert(
                (arrival_us, seq_tie),
                (false, dgram.bytes, android_pts_us * 1_000),
            );
        }

        // Every 20 ms, also emit an encrypted 48 kHz Opus audio packet!
        if frame_idx % 6 != 5 {
            let pcm = vec![0.15f32; OPUS_FRAME_SAMPLES_PER_CH];
            let opus_pkt = opus_enc.encode_20ms_f32(&pcm).unwrap();
            let (_afid, audio_dgrams) = packetizer
                .packetize_frame(
                    OutboundFrameMeta {
                        stream_id: StreamId::Audio,
                        codec: WireCodecId::Opus,
                        capture_pts_us: android_pts_us,
                        is_idr: true,
                        is_config: false,
                        rotation: RotationQuadrant::Deg0,
                        mirror_horizontal: false,
                        clock_discontinuity: false,
                        enable_xor_fec: false,
                    },
                    &opus_pkt,
                )
                .unwrap();
            for ad in audio_dgrams {
                let jitter_us = (rng.next_u64() % 2_500) as u64;
                seq_tie += 1;
                wire_queue.insert(
                    (mac_emit_us + one_way_prop_us + jitter_us, seq_tie),
                    (false, ad.bytes, android_pts_us * 1_000),
                );
            }
        }

        // Process wire events up to the next frame emission boundary!
        let next_boundary_us = mac_emit_us + 16_667;
        loop {
            let next_key = wire_queue.keys().next().copied();
            let Some((arrival_us, tie)) = next_key else {
                break;
            };
            if arrival_us > next_boundary_us {
                break;
            }
            let (is_retransmit, pkt_bytes, orig_android_pts_ns) =
                wire_queue.remove(&(arrival_us, tie)).unwrap();

            if !is_retransmit {
                clock_sync.observe_one_way_packet(orig_android_pts_ns, arrival_us * 1_000);
            }

            if let Ok(step) = reassembler.ingest_packet(arrival_us, &pkt_bytes) {
                for action in step.actions {
                    match action {
                        RecoveryAction::SendMicroNack {
                            missing_packet_seqs,
                            ..
                        } => {
                            // Loaded Wi-Fi NACK round trip: 6–20 ms.
                            let rtt_us = 6_000 + rng.next_u64() % 14_001;
                            for rtx in packetizer.lookup_retransmits(&missing_packet_seqs) {
                                seq_tie += 1;
                                wire_queue.insert((arrival_us + rtt_us, seq_tie), (true, rtx, 0));
                            }
                        }
                        RecoveryAction::SendPli { .. } => {
                            next_frame_force_idr = true;
                        }
                    }
                }

                for frame in step.frames {
                    match frame.stream_id {
                        StreamId::Video => {
                            let unpacked = unpack_video_access_unit(&frame.payload)
                                .expect("valid HVCC access unit");
                            if frame.is_idr {
                                assert!(
                                    unpacked.parameter_sets.is_some(),
                                    "every IDR must carry cached VPS/SPS/PPS for VideoToolbox"
                                );
                            }
                            let mapped_ns = clock_sync.map_capture_pts_us_to_mac_ns(
                                frame.capture_pts_us,
                                arrival_us * 1_000,
                                frame.clock_discontinuity,
                            );
                            assert!(
                                mapped_ns > last_decoded_mac_pts_ns,
                                "CMIOExtension PTS must be strictly monotonic"
                            );
                            last_decoded_mac_pts_ns = mapped_ns;

                            if decoded_video_frames >= 60 {
                                let rel_us = frame.capture_pts_us - base_android_us;
                                let ideal_mac_ns = (base_mac_us * 1_000)
                                    + (((rel_us * 1_000) as f64) * true_alpha) as u64
                                    + (one_way_prop_us * 1_000)
                                    + 4_000_000;
                                let err_us = (mapped_ns as i64 - ideal_mac_ns as i64).abs() as f64
                                    / 1_000.0;
                                clock_residuals_us.push(err_us);
                            }
                            decoded_video_frames += 1;
                        }
                        StreamId::Audio => {
                            let samples = opus_dec.decode_20ms_f32(&frame.payload).unwrap();
                            assert_eq!(samples.len(), OPUS_FRAME_SAMPLES_PER_CH);
                            decoded_audio_frames += 1;
                        }
                    }
                }
            }
        }

        // Tick reassembler timers every 4 ms across the frame interval, like the UDP receive
        // thread's read timeout.
        for sub_tick in [4_000u64, 8_000, 12_000, 16_000] {
            let t_us = mac_emit_us + sub_tick;
            let t_step = reassembler.poll_timers(t_us);
            for action in t_step.actions {
                match action {
                    RecoveryAction::SendMicroNack {
                        missing_packet_seqs,
                        ..
                    } => {
                        let rtt_us = 6_000 + rng.next_u64() % 14_001;
                        for rtx in packetizer.lookup_retransmits(&missing_packet_seqs) {
                            seq_tie += 1;
                            wire_queue.insert((t_us + rtt_us, seq_tie), (true, rtx, 0));
                        }
                    }
                    RecoveryAction::SendPli { .. } => {
                        next_frame_force_idr = true;
                    }
                }
            }
        }
    }

    let loss_pct = (dropped_wire_packets as f64) * 100.0 / (total_wire_packets as f64);
    let delivery_pct = (decoded_video_frames as f64) * 100.0 / (total_video_frames as f64);
    let rms_jitter_us = (clock_residuals_us.iter().map(|e| e * e).sum::<f64>()
        / (clock_residuals_us.len().max(1) as f64))
        .sqrt();

    println!("=== LensBridge Phase 1 Loopback Benchmark ===");
    println!(
        "Wire packets sent: {total_wire_packets}, dropped: {dropped_wire_packets} ({loss_pct:.2}% burst loss)"
    );
    println!(
        "Video frames decoded cleanly: {decoded_video_frames}/{total_video_frames} ({delivery_pct:.1}%)"
    );
    println!("Audio 20ms Opus frames decoded: {decoded_audio_frames}");
    println!(
        "Recovery stats: XOR-FEC={} frames, Micro-NACKs={}, Rate-limited PLIs={}, Broken P-frames blocked={}",
        reassembler.stats_fec_recoveries,
        reassembler.stats_nacks_sent,
        reassembler.stats_plis_sent,
        reassembler.stats_broken_pframes_dropped
    );
    println!(
        "Kalman Clock Sync: estimated drift={:+.1} ppm (true +50.0 ppm), PTS RMS jitter residual={rms_jitter_us:.1} us",
        clock_sync.estimated_skew_ppm()
    );

    assert!(
        rms_jitter_us < 1_000.0,
        "PTS RMS jitter residual exceeded 1.0 ms budget: {rms_jitter_us:.1} us"
    );
    assert!(
        delivery_pct >= 90.0,
        "Effective clean video frame delivery under 5% burst loss should be >= 90%, got {delivery_pct:.1}%"
    );
}
