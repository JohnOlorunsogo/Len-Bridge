//! LensBridge zero-copy bitstream processor, 24B AAD framing, micro-pacer, 3-tier Wi-Fi loss
//! recovery (XOR FEC + Micro-NACK + PLI), 3-tier Pure-Rust USB, and 48 kHz Opus audio engine.

pub mod audio;
pub mod bitstream;
pub mod header;
pub mod pacer;
pub mod reassembly;
pub mod usb_adb;
pub mod usb_aoa;
pub mod usb_ncm;

use lensbridge_crypto::CryptoError;
use thiserror::Error;

/// Transport, framing, bitstream, USB, and audio errors.
#[derive(Debug, Error)]
pub enum TransportError {
    #[error("packet length {0} is shorter than minimum header + tag")]
    PacketTooShort(usize),
    #[error("unsupported media wire version {0}")]
    UnsupportedWireVersion(u8),
    #[error("unsupported media stream id {0}")]
    UnsupportedStreamId(u8),
    #[error("malformed 24-byte media header: {0}")]
    MalformedHeader(&'static str),
    #[error("payload length {0} exceeds path-MTU budget")]
    PayloadExceedsMtu(usize),
    #[error("session tag mismatch (expected 0x{expected:04x}, got 0x{actual:04x})")]
    SessionTagMismatch { expected: u16, actual: u16 },
    #[error("empty encoded bitstream")]
    EmptyBitstream,
    #[error("encoded bitstream exceeds protocol bounds")]
    BitstreamTooLarge,
    #[error("codec parameter set exceeds 64 KiB")]
    ParameterSetTooLarge,
    #[error("malformed HVCC/AVCC wire bitstream")]
    MalformedBitstream,
    #[error("USB protocol error: {0}")]
    UsbProtocol(String),
    #[error("Opus audio codec error: {0}")]
    AudioCodec(String),
    #[error("crypto error: {0}")]
    Crypto(#[from] CryptoError),
    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),
}

#[cfg(test)]
mod tests {
    use lensbridge_crypto::{
        MediaCipherSuite, MediaDirection, StatelessMediaOpener, StatelessMediaSealer,
    };

    use crate::audio::{
        DriftCompensatedAudioBuffer, LowLatencyOpusDecoder, LowLatencyOpusEncoder,
        OPUS_FRAME_SAMPLES_PER_CH,
    };
    #[cfg(all(unix, not(target_os = "android")))]
    use crate::audio::PosixAudioShmWriter;
    use crate::bitstream::{BitstreamConverter, unpack_video_access_unit};
    use crate::header::{
        MAX_MEDIA_DATAGRAM_BYTES, MEDIA_HEADER_BYTES, MEDIA_WIRE_VERSION, MediaPacketHeader,
        RotationQuadrant, StreamId, WireCodecId,
    };
    use crate::pacer::{MediaPacketizer, OutboundFrameMeta};
    use crate::reassembly::{MediaReassembler, ReassemblerConfig, RecoveryAction};
    use crate::usb_adb::{ADB_CMD_CNXN, DirectUsbAdbHeader, format_adb_smart_request, parse_adb_devices_list};
    use crate::usb_aoa::{
        UsbMuxChannel, encode_usb_mux_frame, identify_android_usb_oem, is_in_aoa_accessory_mode,
        try_decode_usb_mux_frame,
    };
    use crate::usb_ncm::{check_default_route_hijack, is_likely_android_usb_ncm_subnet};

    #[test]
    fn media_header_is_24_bytes_with_8_byte_aligned_pts() {
        let hdr = MediaPacketHeader {
            session_tag: 0x4C42,
            version: MEDIA_WIRE_VERSION,
            is_idr: true,
            is_config: true,
            is_fec_parity: false,
            is_eof: true,
            mirror_horizontal: true,
            clock_discontinuity: false,
            stream_id: StreamId::Video,
            rotation: RotationQuadrant::Deg90,
            codec: WireCodecId::Hevc,
            parity_present: true,
            packet_seq: 123_456,
            frame_id: 7_890,
            pkt_idx: 3,
            total_data_pkts: 4,
            capture_pts_us: 0x0102_0304_0506_0708,
        };
        let wire = hdr.encode();
        assert_eq!(wire.len(), MEDIA_HEADER_BYTES);
        assert_eq!(&wire[16..24], &0x0102_0304_0506_0708u64.to_be_bytes());
        assert_eq!(MediaPacketHeader::peek_session_tag(&[0x4C, 0x42]), None);
        let decoded = MediaPacketHeader::decode(&wire).unwrap();
        assert_eq!(decoded, hdr);
    }

    #[test]
    fn hevc_and_avc_annex_b_converter_caches_params_across_oem_split_config_and_idr() {
        // Simulate Samsung/Redmi HEVC MediaCodec emitting separate CODEC_CONFIG (VPS/SPS/PPS)
        // followed by an IDR slice WITHOUT repeated VPS/SPS/PPS, then a P-frame!
        let mut hevc = BitstreamConverter::new(WireCodecId::Hevc);

        let vps = [0x40u8, 0x01, 0x0C, 0x01, 0xFF]; // nal_type = 32 (VPS)
        let sps = [0x42u8, 0x01, 0x01, 0x60, 0x00]; // nal_type = 33 (SPS)
        let pps = [0x44u8, 0x01, 0xC1, 0x73];       // nal_type = 34 (PPS)
        let aud = [0x46u8, 0x01, 0x10];             // nal_type = 35 (AUD -> stripped!)
        let idr = [0x26u8, 0x01, 0xAF, 0xBB, 0xCC]; // nal_type = 19 (IDR_W_RADL)
        let p_slice = [0x02u8, 0x01, 0x11, 0x22];   // nal_type = 1 (TRAIL_R)

        let mut config_buf = Vec::new();
        config_buf.extend_from_slice(&[0, 0, 0, 1]);
        config_buf.extend_from_slice(&vps);
        config_buf.extend_from_slice(&[0, 0, 1]);
        config_buf.extend_from_slice(&sps);
        config_buf.extend_from_slice(&[0, 0, 0, 1]);
        config_buf.extend_from_slice(&pps);

        let (cfg_meta, cfg_wire) = hevc.convert_annex_b(&config_buf).unwrap();
        assert!(cfg_meta.is_config_only);
        assert!(cfg_meta.has_parameter_sets);
        let unpacked_cfg = unpack_video_access_unit(cfg_wire).unwrap();
        assert!(unpacked_cfg.length_prefixed_nals.is_empty());
        assert_eq!(unpacked_cfg.parameter_sets.as_ref().unwrap().vps.as_deref(), Some(&vps[..]));

        // Now send an IDR buffer that only has AUD + IDR slice (no inline VPS/SPS/PPS):
        let mut idr_buf = Vec::new();
        idr_buf.extend_from_slice(&[0, 0, 0, 1]);
        idr_buf.extend_from_slice(&aud);
        idr_buf.extend_from_slice(&[0, 0, 1]);
        idr_buf.extend_from_slice(&idr);

        let (idr_meta, idr_wire) = hevc.convert_annex_b(&idr_buf).unwrap();
        assert!(idr_meta.is_idr);
        assert!(idr_meta.has_parameter_sets);
        let unpacked_idr = unpack_video_access_unit(idr_wire).unwrap();
        let ps = unpacked_idr.parameter_sets.unwrap();
        assert_eq!(ps.vps.unwrap(), vps);
        assert_eq!(ps.sps, sps);
        assert_eq!(ps.pps, pps);
        // HVCC slice must be strictly 4-byte length prefix + IDR payload (AUD stripped):
        assert_eq!(&unpacked_idr.length_prefixed_nals[0..4], &(idr.len() as u32).to_be_bytes());
        assert_eq!(&unpacked_idr.length_prefixed_nals[4..], &idr);

        // Next P-frame carries zero redundant parameter sets:
        let mut p_buf = vec![0, 0, 0, 1];
        p_buf.extend_from_slice(&p_slice);
        let (p_meta, p_wire) = hevc.convert_annex_b(&p_buf).unwrap();
        assert!(!p_meta.is_idr);
        assert!(!p_meta.has_parameter_sets);
        let unpacked_p = unpack_video_access_unit(p_wire).unwrap();
        assert!(unpacked_p.parameter_sets.is_none());
        assert_eq!(&unpacked_p.length_prefixed_nals[4..], &p_slice);
    }

    #[test]
    fn three_tier_recovery_handles_xor_fec_micro_nack_and_pli_reference_continuity() {
        let key = [0x77u8; 32];
        let tag = 0x4C42;
        let sealer =
            StatelessMediaSealer::new(MediaCipherSuite::Aes256Gcm, &key, 1, MediaDirection::AndroidToMac);
        let opener =
            StatelessMediaOpener::new(MediaCipherSuite::Aes256Gcm, &key, 1, MediaDirection::AndroidToMac);

        let mut packetizer = MediaPacketizer::new(tag, sealer);
        let mut reassembler = MediaReassembler::new(tag, opener, ReassemblerConfig::default());

        // 1. Frame 0 (60 KB IDR -> multi-block micro-paced + XOR FEC): drop 1 packet in block 0!
        let idr_payload: Vec<u8> = (0..60_000).map(|i| (i % 251) as u8).collect();
        let (f0_id, f0_pkts) = packetizer
            .packetize_frame(
                OutboundFrameMeta {
                    stream_id: StreamId::Video,
                    codec: WireCodecId::Hevc,
                    capture_pts_us: 1_000_000,
                    is_idr: true,
                    is_config: false,
                    rotation: RotationQuadrant::Deg0,
                    mirror_horizontal: false,
                    clock_discontinuity: false,
                    enable_xor_fec: true,
                },
                &idr_payload,
            )
            .unwrap();
        assert_eq!(f0_id, 0);
        assert!(f0_pkts.iter().all(|p| p.bytes.len() <= MAX_MEDIA_DATAGRAM_BYTES));
        assert!(f0_pkts.last().unwrap().send_offset_us >= 2_500);

        let mut recovered_f0 = None;
        for (i, dgram) in f0_pkts.iter().enumerate() {
            if i == 3 {
                // Drop 1 data packet from the first 16-packet FEC block!
                continue;
            }
            let step = reassembler.ingest_packet(10_000, &dgram.bytes).unwrap();
            for f in step.frames {
                recovered_f0 = Some(f);
            }
        }
        let f0 = recovered_f0.expect("Tier-1 0-RTT XOR FEC must recover single dropped packet");
        assert!(f0.recovered_via_fec);
        assert_eq!(f0.payload, idr_payload);
        assert_eq!(reassembler.stats_fec_recoveries, 1);

        // 2. Frame 1 (P-frame, 5 KB): drop TWO packets in the same block so XOR FEC alone isn't enough,
        //    trigger Tier-2 Micro-NACK after 4 ms reorder window, and complete via RetransmitCache!
        let p1_payload: Vec<u8> = (0..5_000).map(|i| ((i * 7) % 253) as u8).collect();
        let (f1_id, f1_pkts) = packetizer
            .packetize_frame(
                OutboundFrameMeta {
                    stream_id: StreamId::Video,
                    codec: WireCodecId::Hevc,
                    capture_pts_us: 1_016_666,
                    is_idr: false,
                    is_config: false,
                    rotation: RotationQuadrant::Deg0,
                    mirror_horizontal: false,
                    clock_discontinuity: false,
                    enable_xor_fec: true,
                },
                &p1_payload,
            )
            .unwrap();
        assert_eq!(f1_id, 1);

        for (i, dgram) in f1_pkts.iter().enumerate() {
            if i == 1 || i == 2 {
                // Drop 2 data packets in same block!
                continue;
            }
            let step = reassembler.ingest_packet(20_000, &dgram.bytes).unwrap();
            assert!(step.frames.is_empty());
        }

        // Advance clock by 4.5 ms -> Tier-2 Micro-NACK must fire!
        let timer_step = reassembler.poll_timers(24_500);
        assert_eq!(timer_step.actions.len(), 1);
        let RecoveryAction::SendMicroNack {
            frame_id,
            missing_packet_seqs,
        } = &timer_step.actions[0]
        else {
            panic!("expected SendMicroNack");
        };
        assert_eq!(*frame_id, 1);
        assert_eq!(missing_packet_seqs.len(), 2);

        // Retransmit just the FIRST missing packet; XOR FEC immediately recovers the SECOND!
        let retransmits = packetizer.lookup_retransmits(&missing_packet_seqs[..1]);
        assert_eq!(retransmits.len(), 1);
        let rx_step = reassembler.ingest_packet(26_000, &retransmits[0]).unwrap();
        assert_eq!(rx_step.frames.len(), 1);
        assert_eq!(rx_step.frames[0].payload, p1_payload);

        // 3. Frame 2 completely lost -> Frame 3 (P-frame) arrives: Tier-3 MUST block broken P-frame
        //    from reaching VideoToolbox and emit rate-limited PLI!
        let _lost_f2 = packetizer
            .packetize_frame(
                OutboundFrameMeta {
                    stream_id: StreamId::Video,
                    codec: WireCodecId::Hevc,
                    capture_pts_us: 1_033_333,
                    is_idr: false,
                    is_config: false,
                    rotation: RotationQuadrant::Deg0,
                    mirror_horizontal: false,
                    clock_discontinuity: false,
                    enable_xor_fec: false,
                },
                &[1, 2, 3, 4],
            )
            .unwrap();

        let (_f3_id, f3_pkts) = packetizer
            .packetize_frame(
                OutboundFrameMeta {
                    stream_id: StreamId::Video,
                    codec: WireCodecId::Hevc,
                    capture_pts_us: 1_050_000,
                    is_idr: false,
                    is_config: false,
                    rotation: RotationQuadrant::Deg0,
                    mirror_horizontal: false,
                    clock_discontinuity: false,
                    enable_xor_fec: false,
                },
                &[9, 9, 9, 9],
            )
            .unwrap();

        let broken_step = reassembler.ingest_packet(50_000, &f3_pkts[0].bytes).unwrap();
        assert!(
            broken_step.frames.is_empty(),
            "broken P-frame referencing lost Frame 2 must NEVER be delivered to VideoToolbox"
        );
        assert_eq!(reassembler.stats_broken_pframes_dropped, 1);
        assert!(matches!(
            broken_step.actions.as_slice(),
            [RecoveryAction::SendPli { last_good_frame_id: 1, .. }]
        ));
    }

    #[test]
    fn late_micro_nack_retransmit_completes_large_hardware_idr_with_interleaved_audio() {
        let key = [0x5Au8; 32];
        let tag = 0x4C43;
        let sealer =
            StatelessMediaSealer::new(MediaCipherSuite::Aes256Gcm, &key, 1, MediaDirection::AndroidToMac);
        let opener =
            StatelessMediaOpener::new(MediaCipherSuite::Aes256Gcm, &key, 1, MediaDirection::AndroidToMac);
        let mut packetizer = MediaPacketizer::new(tag, sealer);
        let mut reassembler = MediaReassembler::new(tag, opener, ReassemblerConfig::default());

        let meta = |stream_id, is_idr| OutboundFrameMeta {
            stream_id,
            codec: WireCodecId::Hevc,
            capture_pts_us: 2_000_000,
            is_idr,
            is_config: false,
            rotation: RotationQuadrant::Deg0,
            mirror_horizontal: false,
            clock_discontinuity: false,
            enable_xor_fec: true,
        };

        // A real 1080p60 hardware IDR: 180 KB -> ~157 data packets + parity.
        let idr_payload: Vec<u8> = (0..180_000).map(|i| (i % 241) as u8).collect();
        let (_, idr_pkts) = packetizer.packetize_frame(meta(StreamId::Video, true), &idr_payload).unwrap();
        assert!(idr_pkts.len() > 150, "keyframe must span >150 datagrams, got {}", idr_pkts.len());

        // Audio packetized after the keyframe must not evict video retransmit slots.
        let (_, audio_pkts) = packetizer.packetize_frame(meta(StreamId::Audio, false), &[0xA5; 120]).unwrap();

        // Lose two data packets in the first FEC block (XOR FEC cannot recover two).
        let lost: Vec<u32> = idr_pkts[1..=2].iter().map(|p| p.packet_seq).collect();
        let mut frames = Vec::new();
        for (i, p) in idr_pkts.iter().enumerate() {
            if i == 1 || i == 2 {
                continue;
            }
            frames.extend(reassembler.ingest_packet(1_000, &p.bytes).unwrap().frames);
        }
        for p in &audio_pkts {
            reassembler.ingest_packet(1_000, &p.bytes).unwrap();
        }
        assert!(frames.is_empty(), "keyframe cannot complete with two packets lost");

        // After the reorder window the receiver asks for exactly the lost packets.
        let step = reassembler.poll_timers(1_000 + ReassemblerConfig::default().reorder_window_us);
        let nacked = step
            .actions
            .iter()
            .find_map(|a| match a {
                RecoveryAction::SendMicroNack { missing_packet_seqs, .. } => Some(missing_packet_seqs.clone()),
                _ => None,
            })
            .expect("Micro-NACK expected");
        assert_eq!(nacked, lost);

        // Retransmits arrive ~160 packets behind the replay-window head and must still open.
        let retransmits = packetizer.lookup_retransmits(&nacked);
        assert_eq!(retransmits.len(), 2);
        for r in &retransmits {
            frames.extend(reassembler.ingest_packet(6_000, r).expect("late retransmit must open").frames);
        }
        assert_eq!(frames.len(), 1);
        assert!(frames[0].is_idr);
        assert_eq!(frames[0].payload, idr_payload);
    }

    #[test]
    fn micro_nack_targets_exact_seqs_when_parity_or_lone_final_packet_arrives_first() {
        let key = [0x3Cu8; 32];
        let tag = 0x4C44;
        let sealer =
            StatelessMediaSealer::new(MediaCipherSuite::Aes256Gcm, &key, 1, MediaDirection::AndroidToMac);
        let opener =
            StatelessMediaOpener::new(MediaCipherSuite::Aes256Gcm, &key, 1, MediaDirection::AndroidToMac);
        let mut packetizer = MediaPacketizer::new(tag, sealer);
        let mut reassembler = MediaReassembler::new(tag, opener, ReassemblerConfig::default());
        let meta = OutboundFrameMeta {
            stream_id: StreamId::Video,
            codec: WireCodecId::Hevc,
            capture_pts_us: 3_000_000,
            is_idr: true,
            is_config: false,
            rotation: RotationQuadrant::Deg0,
            mirror_horizontal: false,
            clock_discontinuity: false,
            enable_xor_fec: true,
        };
        let chunk = crate::pacer::MAX_FEC_PROTECTED_CHUNK_BYTES;
        let nack_for = |reassembler: &mut MediaReassembler, now: u64| -> Vec<u32> {
            reassembler
                .poll_timers(now)
                .actions
                .into_iter()
                .find_map(|a| match a {
                    RecoveryAction::SendMicroNack { missing_packet_seqs, .. } => Some(missing_packet_seqs),
                    _ => None,
                })
                .expect("Micro-NACK expected")
        };

        // Frame A: 20 data packets (blocks of 16 + 4). Only block-1 parity, then data idx 16, arrive.
        let (_, a) = packetizer.packetize_frame(meta, &vec![0x11; chunk * 20]).unwrap();
        let data_a: Vec<_> = a.iter().filter(|p| !p.is_fec_parity).collect();
        let parity_a: Vec<_> = a.iter().filter(|p| p.is_fec_parity).collect();
        assert_eq!((data_a.len(), parity_a.len()), (20, 2));
        reassembler.ingest_packet(0, &parity_a[1].bytes).unwrap();
        reassembler.ingest_packet(0, &data_a[16].bytes).unwrap();
        let expected: Vec<u32> = data_a
            .iter()
            .enumerate()
            .filter(|(i, _)| *i != 16)
            .map(|(_, p)| p.packet_seq)
            .collect();
        assert_eq!(nack_for(&mut reassembler, 5_000), expected);

        // Frame B: 17 data packets; the final block holds one packet and has no parity of its own.
        let mut reassembler = MediaReassembler::new(
            tag,
            StatelessMediaOpener::new(MediaCipherSuite::Aes256Gcm, &key, 1, MediaDirection::AndroidToMac),
            ReassemblerConfig::default(),
        );
        let (_, b) = packetizer.packetize_frame(meta, &vec![0x22; chunk * 17]).unwrap();
        let data_b: Vec<_> = b.iter().filter(|p| !p.is_fec_parity).collect();
        assert_eq!(data_b.len(), 17);
        reassembler.ingest_packet(0, &data_b[16].bytes).unwrap();
        let expected: Vec<u32> = data_b[..16].iter().map(|p| p.packet_seq).collect();
        assert_eq!(nack_for(&mut reassembler, 5_000), expected);
    }

    #[test]
    fn micro_nack_retransmit_after_a_slow_wifi_round_trip_still_completes_the_frame() {
        let key = [0x6Du8; 32];
        let tag = 0x4C45;
        let sealer =
            StatelessMediaSealer::new(MediaCipherSuite::Aes256Gcm, &key, 1, MediaDirection::AndroidToMac);
        let opener =
            StatelessMediaOpener::new(MediaCipherSuite::Aes256Gcm, &key, 1, MediaDirection::AndroidToMac);
        let mut packetizer = MediaPacketizer::new(tag, sealer);
        let mut reassembler = MediaReassembler::new(tag, opener, ReassemblerConfig::default());
        let meta = |is_idr| OutboundFrameMeta {
            stream_id: StreamId::Video,
            codec: WireCodecId::Hevc,
            capture_pts_us: 4_000_000,
            is_idr,
            is_config: false,
            rotation: RotationQuadrant::Deg0,
            mirror_horizontal: false,
            clock_discontinuity: false,
            enable_xor_fec: true,
        };

        let (_, idr) = packetizer.packetize_frame(meta(true), &[0x01; 4_000]).unwrap();
        for p in &idr {
            reassembler.ingest_packet(0, &p.bytes).unwrap();
        }

        // P-frame loses two packets in one FEC block; the NACK fires at the reorder window.
        let (_, pf) = packetizer.packetize_frame(meta(false), &[0x02; 8_000]).unwrap();
        for (i, p) in pf.iter().enumerate() {
            if i != 1 && i != 2 {
                reassembler.ingest_packet(16_000, &p.bytes).unwrap();
            }
        }
        let nack = reassembler
            .poll_timers(20_000)
            .actions
            .into_iter()
            .find_map(|a| match a {
                RecoveryAction::SendMicroNack { missing_packet_seqs, .. } => Some(missing_packet_seqs),
                _ => None,
            })
            .expect("Micro-NACK expected");

        // The retransmit lands 22 ms after the frame's first packet (18 ms Wi-Fi round trip).
        // The UDP receive thread polls timers every ~4 ms while waiting for it.
        let mut frames = Vec::new();
        let mut actions = Vec::new();
        for now in (24_000..38_000).step_by(4_000) {
            let step = reassembler.poll_timers(now);
            frames.extend(step.frames);
            actions.extend(step.actions);
        }
        for r in packetizer.lookup_retransmits(&nack) {
            let step = reassembler.ingest_packet(38_000, &r).unwrap();
            frames.extend(step.frames);
            actions.extend(step.actions);
        }
        assert_eq!(frames.len(), 1, "P-frame must complete from the retransmit");
        assert!(!frames[0].is_idr);
        assert!(
            !actions.iter().any(|a| matches!(a, RecoveryAction::SendPli { .. })),
            "no keyframe request when the retransmit arrives in time"
        );
        assert_eq!(reassembler.stats_plis_sent, 0);
    }

    #[test]
    fn mid_stream_config_frame_preserves_subsequent_pframe_continuity() {
        let key = [0x55u8; 32];
        let tag = 0x4C42;
        let sealer = StatelessMediaSealer::new(
            MediaCipherSuite::Aes256Gcm,
            &key,
            1,
            MediaDirection::AndroidToMac,
        );
        let opener = StatelessMediaOpener::new(
            MediaCipherSuite::Aes256Gcm,
            &key,
            1,
            MediaDirection::AndroidToMac,
        );

        let mut packetizer = MediaPacketizer::new(tag, sealer);
        let mut reassembler = MediaReassembler::new(tag, opener, ReassemblerConfig::default());

        let make_meta = |is_idr: bool, is_config: bool, pts: u64| OutboundFrameMeta {
            stream_id: StreamId::Video,
            codec: WireCodecId::Hevc,
            capture_pts_us: pts,
            is_idr,
            is_config,
            rotation: RotationQuadrant::Deg0,
            mirror_horizontal: false,
            clock_discontinuity: false,
            enable_xor_fec: false,
        };

        // Frame 0: IDR
        let (_, f0) = packetizer.packetize_frame(make_meta(true, false, 1000), &[1, 2, 3]).unwrap();
        let s0 = reassembler.ingest_packet(10_000, &f0[0].bytes).unwrap();
        assert_eq!(s0.frames.len(), 1);

        // Frame 1: mid-stream config-only frame (e.g. MediaCodec onOutputFormatChanged)
        let (_, f1) = packetizer.packetize_frame(make_meta(false, true, 2000), &[4, 5]).unwrap();
        let s1 = reassembler.ingest_packet(20_000, &f1[0].bytes).unwrap();
        assert_eq!(s1.frames.len(), 1);
        assert!(s1.frames[0].is_config);

        // Frame 2: P-frame immediately following config-only frame must NOT be dropped!
        let (_, f2) = packetizer.packetize_frame(make_meta(false, false, 3000), &[6, 7, 8]).unwrap();
        let s2 = reassembler.ingest_packet(30_000, &f2[0].bytes).unwrap();
        assert_eq!(s2.frames.len(), 1);
        assert_eq!(s2.frames[0].payload, vec![6, 7, 8]);
        assert_eq!(reassembler.stats_broken_pframes_dropped, 0);
    }

    #[test]
    fn config_only_frame_after_a_lost_frame_never_validates_the_next_pframe() {
        let key = [0x56u8; 32];
        let tag = 0x4C46;
        let new_pair = || {
            (
                MediaPacketizer::new(
                    tag,
                    StatelessMediaSealer::new(MediaCipherSuite::Aes256Gcm, &key, 1, MediaDirection::AndroidToMac),
                ),
                MediaReassembler::new(
                    tag,
                    StatelessMediaOpener::new(MediaCipherSuite::Aes256Gcm, &key, 1, MediaDirection::AndroidToMac),
                    ReassemblerConfig::default(),
                ),
            )
        };
        let meta = |is_idr: bool, is_config: bool| OutboundFrameMeta {
            stream_id: StreamId::Video,
            codec: WireCodecId::Hevc,
            capture_pts_us: 5_000_000,
            is_idr,
            is_config,
            rotation: RotationQuadrant::Deg0,
            mirror_horizontal: false,
            clock_discontinuity: false,
            enable_xor_fec: true,
        };
        let emitted = |r: &mut MediaReassembler, now: u64, pkts: &[crate::pacer::PacedDatagram]| {
            let mut ids = Vec::new();
            let mut plis = 0;
            for p in pkts {
                let step = r.ingest_packet(now, &p.bytes).unwrap();
                ids.extend(step.frames.iter().map(|f| f.frame_id));
                plis += step.actions.iter().filter(|a| matches!(a, RecoveryAction::SendPli { .. })).count();
            }
            (ids, plis)
        };

        // Case 1: P-frame 2 is lost entirely, then config frame 3 and P-frame 4 arrive.
        let (mut pk, mut r) = new_pair();
        let (_, f0) = pk.packetize_frame(meta(true, false), &[1; 500]).unwrap();
        let (_, f1) = pk.packetize_frame(meta(false, false), &[2; 500]).unwrap();
        let (_, _f2_lost) = pk.packetize_frame(meta(false, false), &[3; 500]).unwrap();
        let (_, f3) = pk.packetize_frame(meta(false, true), &[4; 40]).unwrap();
        let (_, f4) = pk.packetize_frame(meta(false, false), &[5; 500]).unwrap();
        assert_eq!(emitted(&mut r, 0, &f0).0, vec![0]);
        assert_eq!(emitted(&mut r, 16_000, &f1).0, vec![1]);
        let (ids3, plis3) = emitted(&mut r, 48_000, &f3);
        assert_eq!(ids3, vec![3], "parameter sets still reach the decoder");
        assert_eq!(plis3, 1, "the gap must trigger a keyframe request");
        assert!(emitted(&mut r, 64_000, &f4).0.is_empty(), "P-frame 4 references lost frame 2");

        // Case 2: P-frame 1 is incomplete while config frame 2 and P-frame 3 are complete.
        let (mut pk, mut r) = new_pair();
        let (_, f0) = pk.packetize_frame(meta(true, false), &[1; 500]).unwrap();
        let (_, f1) = pk.packetize_frame(meta(false, false), &[2; 5_000]).unwrap();
        let (_, f2) = pk.packetize_frame(meta(false, true), &[3; 40]).unwrap();
        let (_, f3) = pk.packetize_frame(meta(false, false), &[4; 500]).unwrap();
        assert_eq!(emitted(&mut r, 0, &f0).0, vec![0]);
        assert!(emitted(&mut r, 16_000, &f1[3..]).0.is_empty(), "frame 1 is missing 3 packets");
        assert!(emitted(&mut r, 17_000, &f2).0.is_empty(), "config must not skip incomplete frame 1");
        assert!(emitted(&mut r, 18_000, &f3).0.is_empty());
        let mut after_expiry = Vec::new();
        for now in (20_000..=60_000).step_by(4_000) {
            after_expiry.extend(r.poll_timers(now).frames.into_iter().map(|f| f.frame_id));
        }
        assert!(!after_expiry.contains(&3), "P-frame 3 must wait for the next IDR, got {after_expiry:?}");
        assert!(r.stats_plis_sent >= 1);
    }

    #[test]
    fn receiver_loss_counts_missing_and_nack_recovered_packets_as_network_loss() {
        let key = [0x33u8; 32];
        let tag = 0x1234;
        let sealer =
            StatelessMediaSealer::new(MediaCipherSuite::Aes256Gcm, &key, 1, MediaDirection::AndroidToMac);
        let opener =
            StatelessMediaOpener::new(MediaCipherSuite::Aes256Gcm, &key, 1, MediaDirection::AndroidToMac);
        let mut packetizer = MediaPacketizer::new(tag, sealer);
        let mut reassembler = MediaReassembler::new(tag, opener, ReassemblerConfig::default());
        let meta = |is_idr| OutboundFrameMeta {
            stream_id: StreamId::Video,
            codec: WireCodecId::Hevc,
            capture_pts_us: 1_000_000,
            is_idr,
            is_config: false,
            rotation: RotationQuadrant::Deg0,
            mirror_horizontal: false,
            clock_discontinuity: false,
            enable_xor_fec: false,
        };

        // Clean frame: no loss.
        let (_, pkts) = packetizer.packetize_frame(meta(true), &vec![7u8; 50_000]).unwrap();
        let n = pkts.len() as u64;
        for p in &pkts {
            reassembler.ingest_packet(1_000, &p.bytes).unwrap();
        }
        assert_eq!(reassembler.take_interval_loss_ppm(10), Some(0));
        assert_eq!(reassembler.take_interval_loss_ppm(10), None, "nothing new expected");

        // Next frame: drop 2 packets, NACK-recover them. Residual loss is zero but the network
        // still lost 2 of n packets, which is what bitrate control needs to see.
        let (_, pkts) = packetizer.packetize_frame(meta(false), &vec![9u8; 50_000]).unwrap();
        assert_eq!(pkts.len() as u64, n);
        for (i, p) in pkts.iter().enumerate() {
            if i == 3 || i == 4 {
                continue;
            }
            reassembler.ingest_packet(2_000, &p.bytes).unwrap();
        }
        let step = reassembler.poll_timers(2_000 + ReassemblerConfig::default().reorder_window_us);
        let nacked = step
            .actions
            .iter()
            .find_map(|a| match a {
                RecoveryAction::SendMicroNack { missing_packet_seqs, .. } => Some(missing_packet_seqs.clone()),
                _ => None,
            })
            .expect("nack");
        let mut frames = Vec::new();
        for r in packetizer.lookup_retransmits(&nacked) {
            frames.extend(reassembler.ingest_packet(6_000, &r).unwrap().frames);
        }
        assert_eq!(frames.len(), 1, "frame recovered");
        assert_eq!(reassembler.take_interval_loss_ppm(10), Some((2 * 1_000_000 / n) as u32));

        // Third frame: the last packet never arrives at all.
        let (_, pkts) = packetizer.packetize_frame(meta(false), &vec![5u8; 50_000]).unwrap();
        for p in &pkts[..pkts.len() - 1] {
            reassembler.ingest_packet(9_000, &p.bytes).unwrap();
        }
        // Not yet visible: seq accounting only knows packets up to the highest received.
        assert_eq!(reassembler.take_interval_loss_ppm(10), Some(0));
        // ...but a gap before the next arrival is.
        let (_, next) = packetizer.packetize_frame(meta(false), &[1u8; 900]).unwrap();
        reassembler.ingest_packet(10_000, &next[0].bytes).unwrap();
        assert_eq!(reassembler.take_interval_loss_ppm(1), Some(500_000), "1 lost of 2 due");
    }

    #[test]
    fn pure_rust_opus_48khz_inband_fec_and_posix_shm_ring_roundtrip() {
        let mut enc = LowLatencyOpusEncoder::new(1, 64_000).unwrap();
        let mut dec = LowLatencyOpusDecoder::new(1).unwrap();
        let mut drift_buf = DriftCompensatedAudioBuffer::new(1);

        let mut packets = Vec::new();
        for frame_idx in 0..5usize {
            let pcm: Vec<f32> = (0..OPUS_FRAME_SAMPLES_PER_CH)
                .map(|s| {
                    let t = ((frame_idx * OPUS_FRAME_SAMPLES_PER_CH + s) as f32) / 48_000.0;
                    (2.0 * std::f32::consts::PI * 440.0 * t).sin() * 0.4
                })
                .collect();
            packets.push(enc.encode_20ms_f32(&pcm).unwrap());
        }

        let d0 = dec.decode_20ms_f32(&packets[0]).unwrap();
        assert_eq!(d0.len(), OPUS_FRAME_SAMPLES_PER_CH);
        drift_buf.push_interleaved(&d0);

        // Simulate packet[1] dropped -> recover from packet[2]'s in-band FEC!
        let d1_fec = dec.decode_lost_frame_fec(&packets[2]).unwrap();
        assert_eq!(d1_fec.len(), OPUS_FRAME_SAMPLES_PER_CH);
        drift_buf.push_interleaved(&d1_fec);

        let d2 = dec.decode_20ms_f32(&packets[2]).unwrap();
        drift_buf.push_interleaved(&d2);

        // Write into a unique test POSIX shared memory region and read back!
        let test_shm = format!("/lb_test_aud_{}", std::process::id());
        let mut shm = PosixAudioShmWriter::create_with_name(&test_shm, 1, true).unwrap();
        let mut chunk = vec![0.0f32; OPUS_FRAME_SAMPLES_PER_CH];
        drift_buf.pop_interleaved(&mut chunk);
        shm.write_frames(&chunk, 123_456_789);

        let mut readback = vec![0.0f32; OPUS_FRAME_SAMPLES_PER_CH];
        let total = shm.read_latest_frames(&mut readback);
        assert_eq!(total, OPUS_FRAME_SAMPLES_PER_CH as u64);
        assert_eq!(readback, chunk);
    }

    #[test]
    fn usb_adb_aoa_and_ncm_helpers_support_samsung_and_redmi() {
        assert_eq!(identify_android_usb_oem(0x04E8), Some("Samsung"));
        assert_eq!(identify_android_usb_oem(0x2717), Some("Xiaomi / Redmi"));
        assert!(is_in_aoa_accessory_mode(0x18D1, 0x2D01));

        let mux = encode_usb_mux_frame(UsbMuxChannel::Media, &[1, 2, 3, 4, 5]).unwrap();
        let (ch, slice, used) = try_decode_usb_mux_frame(&mux).unwrap().unwrap();
        assert_eq!(ch, UsbMuxChannel::Media);
        assert_eq!(slice, &[1, 2, 3, 4, 5]);
        assert_eq!(used, mux.len());

        assert_eq!(
            format_adb_smart_request("host:devices-l"),
            b"000ehost:devices-l"
        );
        let devs = parse_adb_devices_list(
            "R58N123ABCD            device usb:1-1 product:dm3q model:SM_S918B device:dm3q\n\
             9a8b7c6d               device usb:1-2 model:Redmi_Note_13_Pro\n",
        );
        assert_eq!(devs.len(), 2);
        assert_eq!(devs[0].model.as_deref(), Some("SM S918B"));
        assert_eq!(devs[1].model.as_deref(), Some("Redmi Note 13 Pro"));

        let adb_hdr = DirectUsbAdbHeader::build(ADB_CMD_CNXN, 0x0100_0000, 4096, b"host::");
        let parsed_hdr = DirectUsbAdbHeader::decode(&adb_hdr.encode()).unwrap();
        assert_eq!(parsed_hdr, adb_hdr);

        assert!(is_likely_android_usb_ncm_subnet("192.168.42.100".parse().unwrap()));
        let routes = "default            192.168.42.129     UGScg          en8\n\
                      default            192.168.1.1        UGScIg         en0\n";
        assert!(check_default_route_hijack(routes, "en8"));
        assert!(!check_default_route_hijack(routes, "en0"));
    }
}
