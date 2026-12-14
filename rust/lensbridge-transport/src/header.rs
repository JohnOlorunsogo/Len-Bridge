//! Exact 24-byte cleartext AAD media header with 8-byte aligned `capture_pts_us`.

use serde::{Deserialize, Serialize};

use crate::TransportError;

/// Current wire protocol version (`0..=3`, stored in top 2 bits of `ver_flags`).
pub const MEDIA_WIRE_VERSION: u8 = 1;

/// Exact cleartext AAD header size in bytes.
pub const MEDIA_HEADER_BYTES: usize = 24;

/// AEAD authentication tag size in bytes.
pub const MEDIA_TAG_BYTES: usize = 16;

/// Strict path-MTU safe maximum datagram size (`24B AAD + 1160B payload + 16B tag = 1200B`).
pub const MAX_MEDIA_DATAGRAM_BYTES: usize = 1200;

/// Maximum encrypted payload size inside a single 1200-byte media packet.
pub const MAX_MEDIA_PAYLOAD_BYTES: usize =
    MAX_MEDIA_DATAGRAM_BYTES - MEDIA_HEADER_BYTES - MEDIA_TAG_BYTES;

/// Logical stream identifier encoded in `stream_meta` bits `7..5`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[repr(u8)]
pub enum StreamId {
    Video = 0,
    Audio = 1,
}

impl StreamId {
    /// Converts a 3-bit integer into a [`StreamId`].
    pub fn from_u8(val: u8) -> Result<Self, TransportError> {
        match val & 0x07 {
            0 => Ok(Self::Video),
            1 => Ok(Self::Audio),
            other => Err(TransportError::UnsupportedStreamId(other)),
        }
    }
}

/// Media codec identifier encoded in `stream_meta` bits `2..1`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[repr(u8)]
pub enum WireCodecId {
    Hevc = 0,
    Avc = 1,
    Opus = 2,
    RawPcm = 3,
}

impl WireCodecId {
    /// Converts a 2-bit integer into a [`WireCodecId`].
    pub const fn from_u8(val: u8) -> Self {
        match val & 0x03 {
            0 => Self::Hevc,
            1 => Self::Avc,
            2 => Self::Opus,
            _ => Self::RawPcm,
        }
    }
}

/// 90-degree clockwise rotation quadrant encoded in `stream_meta` bits `4..3`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[repr(u8)]
pub enum RotationQuadrant {
    Deg0 = 0,
    Deg90 = 1,
    Deg180 = 2,
    Deg270 = 3,
}

impl RotationQuadrant {
    /// Converts a 2-bit integer into a [`RotationQuadrant`].
    pub const fn from_u8(val: u8) -> Self {
        match val & 0x03 {
            0 => Self::Deg0,
            1 => Self::Deg90,
            2 => Self::Deg180,
            _ => Self::Deg270,
        }
    }
}

/// Naturally aligned 24-byte cleartext AAD header prepended to every UDP datagram or USB media chunk.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MediaPacketHeader {
    pub session_tag: u16,
    pub version: u8,
    pub is_idr: bool,
    pub is_config: bool,
    pub is_fec_parity: bool,
    pub is_eof: bool,
    pub mirror_horizontal: bool,
    pub clock_discontinuity: bool,
    pub stream_id: StreamId,
    pub rotation: RotationQuadrant,
    pub codec: WireCodecId,
    pub parity_present: bool,
    pub packet_seq: u32,
    pub frame_id: u32,
    pub pkt_idx: u16,
    pub total_data_pkts: u16,
    pub capture_pts_us: u64,
}

impl MediaPacketHeader {
    /// Encodes this header into its exact 24-byte big-endian wire representation (also used as AEAD AAD).
    #[inline]
    pub fn encode(&self) -> [u8; MEDIA_HEADER_BYTES] {
        let mut out = [0u8; MEDIA_HEADER_BYTES];
        out[0..2].copy_from_slice(&self.session_tag.to_be_bytes());

        let ver_flags = ((self.version & 0x03) << 6)
            | ((self.is_idr as u8) << 5)
            | ((self.is_config as u8) << 4)
            | ((self.is_fec_parity as u8) << 3)
            | ((self.is_eof as u8) << 2)
            | ((self.mirror_horizontal as u8) << 1)
            | (self.clock_discontinuity as u8);
        out[2] = ver_flags;

        let stream_meta = (((self.stream_id as u8) & 0x07) << 5)
            | (((self.rotation as u8) & 0x03) << 3)
            | (((self.codec as u8) & 0x03) << 1)
            | (self.parity_present as u8);
        out[3] = stream_meta;

        out[4..8].copy_from_slice(&self.packet_seq.to_be_bytes());
        out[8..12].copy_from_slice(&self.frame_id.to_be_bytes());
        out[12..14].copy_from_slice(&self.pkt_idx.to_be_bytes());
        out[14..16].copy_from_slice(&self.total_data_pkts.to_be_bytes());
        // Offset 16..24: naturally 8-byte aligned u64 sensor timestamp.
        out[16..24].copy_from_slice(&self.capture_pts_us.to_be_bytes());
        out
    }

    /// Peeks `session_tag` in O(1) before running any full header parse or AEAD work.
    #[inline]
    pub fn peek_session_tag(packet: &[u8]) -> Option<u16> {
        if packet.len() < MEDIA_HEADER_BYTES + MEDIA_TAG_BYTES {
            return None;
        }
        Some(u16::from_be_bytes([packet[0], packet[1]]))
    }

    /// Decodes a 24-byte wire header and validates version and packet bounds.
    pub fn decode(bytes: &[u8]) -> Result<Self, TransportError> {
        if bytes.len() < MEDIA_HEADER_BYTES {
            return Err(TransportError::PacketTooShort(bytes.len()));
        }
        let session_tag = u16::from_be_bytes([bytes[0], bytes[1]]);
        let ver_flags = bytes[2];
        let version = (ver_flags >> 6) & 0x03;
        if version != MEDIA_WIRE_VERSION {
            return Err(TransportError::UnsupportedWireVersion(version));
        }

        let stream_meta = bytes[3];
        let stream_id = StreamId::from_u8((stream_meta >> 5) & 0x07)?;
        let rotation = RotationQuadrant::from_u8((stream_meta >> 3) & 0x03);
        let codec = WireCodecId::from_u8((stream_meta >> 1) & 0x03);
        let parity_present = (stream_meta & 0x01) != 0;

        let packet_seq = u32::from_be_bytes([bytes[4], bytes[5], bytes[6], bytes[7]]);
        let frame_id = u32::from_be_bytes([bytes[8], bytes[9], bytes[10], bytes[11]]);
        let pkt_idx = u16::from_be_bytes([bytes[12], bytes[13]]);
        let total_data_pkts = u16::from_be_bytes([bytes[14], bytes[15]]);
        let capture_pts_us = u64::from_be_bytes([
            bytes[16], bytes[17], bytes[18], bytes[19], bytes[20], bytes[21], bytes[22], bytes[23],
        ]);

        if total_data_pkts == 0 {
            return Err(TransportError::MalformedHeader("total_data_pkts cannot be 0"));
        }
        let is_fec_parity = ((ver_flags >> 3) & 0x01) != 0;
        if !is_fec_parity && pkt_idx >= total_data_pkts {
            return Err(TransportError::MalformedHeader(
                "pkt_idx must be < total_data_pkts for data packets",
            ));
        }

        Ok(Self {
            session_tag,
            version,
            is_idr: ((ver_flags >> 5) & 0x01) != 0,
            is_config: ((ver_flags >> 4) & 0x01) != 0,
            is_fec_parity,
            is_eof: ((ver_flags >> 2) & 0x01) != 0,
            mirror_horizontal: ((ver_flags >> 1) & 0x01) != 0,
            clock_discontinuity: (ver_flags & 0x01) != 0,
            stream_id,
            rotation,
            codec,
            parity_present,
            packet_seq,
            frame_id,
            pkt_idx,
            total_data_pkts,
            capture_pts_us,
        })
    }
}
