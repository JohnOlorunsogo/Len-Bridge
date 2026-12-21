//! Protobuf v3 control-plane wire schema and bounded length-delimited framing.

use bytes::{Buf, BufMut, BytesMut};
use prost::Message;
use thiserror::Error;

/// Generated Protobuf v3 control types (`lensbridge.control.v1`).
pub mod control {
    include!(concat!(env!("OUT_DIR"), "/lensbridge.control.v1.rs"));
}

pub use control::*;

/// Maximum allowed serialized control envelope size (64 KiB) to prevent
/// allocation amplification on untrusted TCP/USB streams.
pub const MAX_CONTROL_FRAME_BYTES: usize = 64 * 1024;

/// Errors returned while encoding or decoding control-plane messages.
#[derive(Debug, Error)]
pub enum ProtoError {
    #[error("control frame length {0} exceeds maximum {MAX_CONTROL_FRAME_BYTES}")]
    FrameTooLarge(usize),
    #[error("control frame payload cannot be empty")]
    EmptyFrame,
    #[error("protobuf encode error: {0}")]
    Encode(#[from] prost::EncodeError),
    #[error("protobuf decode error: {0}")]
    Decode(#[from] prost::DecodeError),
}

/// Encodes a [`ControlEnvelope`] with a 4-byte big-endian length prefix for
/// reliable TCP or USB control streams.
pub fn encode_framed_envelope(envelope: &ControlEnvelope) -> Result<Vec<u8>, ProtoError> {
    let encoded_len = envelope.encoded_len();
    if encoded_len == 0 {
        return Err(ProtoError::EmptyFrame);
    }
    if encoded_len > MAX_CONTROL_FRAME_BYTES {
        return Err(ProtoError::FrameTooLarge(encoded_len));
    }
    let mut out = Vec::with_capacity(4 + encoded_len);
    out.put_u32(encoded_len as u32);
    envelope.encode(&mut out)?;
    Ok(out)
}

/// Attempts to decode the next 4-byte big-endian length-prefixed
/// [`ControlEnvelope`] from a streaming [`BytesMut`] receive buffer.
///
/// Returns `Ok(None)` when more bytes are needed from the underlying socket.
pub fn try_decode_framed_envelope(
    buf: &mut BytesMut,
) -> Result<Option<ControlEnvelope>, ProtoError> {
    if buf.len() < 4 {
        return Ok(None);
    }
    let frame_len = u32::from_be_bytes([buf[0], buf[1], buf[2], buf[3]]) as usize;
    if frame_len == 0 {
        return Err(ProtoError::EmptyFrame);
    }
    if frame_len > MAX_CONTROL_FRAME_BYTES {
        return Err(ProtoError::FrameTooLarge(frame_len));
    }
    if buf.len() < 4 + frame_len {
        return Ok(None);
    }
    buf.advance(4);
    let payload = buf.split_to(frame_len);
    let envelope = ControlEnvelope::decode(payload)?;
    Ok(Some(envelope))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::control::control_envelope::Payload;

    #[test]
    fn roundtrips_start_stream_and_telemetry_envelopes() {
        let start = ControlEnvelope {
            seq: 1,
            sent_mono_us: 42_000,
            payload: Some(Payload::StartStream(StartStream {
                video: Some(VideoFormatSpec {
                    width: 1920,
                    height: 1080,
                    fps: 60,
                    target_bitrate_kbps: 12_000,
                    codec: VideoCodec::Hevc as i32,
                    low_latency_fec: true,
                }),
                enable_audio: true,
                preferred_lens_id: "0".to_string(),
                zoom_ratio: 1.0,
                oled_blackout: true,
            })),
        };

        let telemetry = ControlEnvelope {
            seq: 2,
            sent_mono_us: 58_666,
            payload: Some(Payload::DeviceTelemetry(DeviceTelemetry {
                battery_percent: 87,
                is_charging: true,
                thermal_status: ThermalStatus::Light as i32,
                rtt_us: 1_850,
                packet_loss_ppm: 120,
                bitrate_kbps: 11_800,
                encoded_fps: 59.94,
                stationary_mount_active: true,
                active_lens_id: "0".to_string(),
                active_zoom_ratio: 0.5,
                active_transport: TransportKind::UsbAoa as i32,
                oled_blackout_active: true,
            })),
        };

        let mut stream_buf = BytesMut::new();
        let bytes1 = encode_framed_envelope(&start).expect("encode start");
        let bytes2 = encode_framed_envelope(&telemetry).expect("encode telemetry");

        // Feed partial bytes first to verify streaming reassembly.
        stream_buf.extend_from_slice(&bytes1[..3]);
        assert!(try_decode_framed_envelope(&mut stream_buf).unwrap().is_none());
        stream_buf.extend_from_slice(&bytes1[3..10]);
        assert!(try_decode_framed_envelope(&mut stream_buf).unwrap().is_none());
        stream_buf.extend_from_slice(&bytes1[10..]);
        stream_buf.extend_from_slice(&bytes2);

        let decoded1 = try_decode_framed_envelope(&mut stream_buf)
            .unwrap()
            .expect("first envelope");
        let decoded2 = try_decode_framed_envelope(&mut stream_buf)
            .unwrap()
            .expect("second envelope");
        assert!(try_decode_framed_envelope(&mut stream_buf).unwrap().is_none());

        assert_eq!(decoded1, start);
        assert_eq!(decoded2, telemetry);
    }

    #[test]
    fn rejects_zero_length_and_oversized_frame_prefixes() {
        let mut zero_buf = BytesMut::from(&[0u8, 0, 0, 0][..]);
        assert!(matches!(
            try_decode_framed_envelope(&mut zero_buf),
            Err(ProtoError::EmptyFrame)
        ));

        let oversized = (MAX_CONTROL_FRAME_BYTES as u32) + 1;
        let mut big_buf = BytesMut::from(&oversized.to_be_bytes()[..]);
        assert!(matches!(
            try_decode_framed_envelope(&mut big_buf),
            Err(ProtoError::FrameTooLarge(_))
        ));
    }

    #[test]
    fn roundtrips_micro_nack_and_capabilities_for_samsung_and_redmi() {
        let caps = ControlEnvelope {
            seq: 9,
            sent_mono_us: 100_000,
            payload: Some(Payload::CapabilitiesReport(CapabilitiesReport {
                manufacturer: "Xiaomi".to_string(),
                model: "Redmi Note 13 Pro".to_string(),
                android_sdk_int: 35,
                supports_hevc_hw: true,
                supports_avc_hw: true,
                lenses: vec![
                    LensCapability {
                        lens_id: "0".to_string(),
                        label: "1x Main".to_string(),
                        facing: LensFacing::Back as i32,
                        min_zoom_ratio: 0.5,
                        max_zoom_ratio: 10.0,
                        focal_length_mm: 5.4,
                        is_logical_multi_camera: true,
                        supports_60fps: true,
                        supports_4k: true,
                        default_zoom_ratio: 1.0,
                        is_ultra_wide: false,
                        is_telephoto: false,
                    },
                    LensCapability {
                        lens_id: "2".to_string(),
                        label: "0.5x Ultra-Wide".to_string(),
                        facing: LensFacing::Back as i32,
                        min_zoom_ratio: 1.0,
                        max_zoom_ratio: 2.0,
                        focal_length_mm: 1.95,
                        is_logical_multi_camera: false,
                        supports_60fps: false,
                        supports_4k: false,
                        default_zoom_ratio: 1.0,
                        is_ultra_wide: true,
                        is_telephoto: false,
                    },
                ],
            })),
        };

        let nack = ControlEnvelope {
            seq: 10,
            sent_mono_us: 101_500,
            payload: Some(Payload::MicroNack(MicroNack {
                frame_id: 412,
                missing_packet_seqs: vec![9801, 9803],
            })),
        };

        for env in [caps, nack] {
            let wire = encode_framed_envelope(&env).unwrap();
            let mut buf = BytesMut::from(&wire[..]);
            let parsed = try_decode_framed_envelope(&mut buf).unwrap().unwrap();
            assert_eq!(parsed, env);
        }
    }
}
