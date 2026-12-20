//! Encrypted media packetizer, 1-packet XOR FEC generator, sub-ms IDR burst micro-pacer,
//! 512-slot Micro-NACK retransmit ring, and `DSCP CS4` UDP socket configurator.

use std::net::UdpSocket;

use lensbridge_crypto::StatelessMediaSealer;
use socket2::SockRef;

use crate::TransportError;
use crate::header::{
    MAX_MEDIA_DATAGRAM_BYTES, MAX_MEDIA_PAYLOAD_BYTES, MEDIA_HEADER_BYTES, MEDIA_WIRE_VERSION,
    MediaPacketHeader, RotationQuadrant, StreamId, WireCodecId,
};

/// Maximum number of data packets protected by one XOR FEC parity packet (`~6.25%` overhead on IDRs).
pub const FEC_BLOCK_MAX_DATA_PKTS: usize = 16;

/// Header size inside an encrypted XOR FEC parity payload (`[block_start: u16, block_count: u8, rsv: u8, len_xor: u16]`).
pub const FEC_PARITY_META_BYTES: usize = 6;

/// Maximum data chunk size when XOR FEC parity is enabled so `6B meta + chunk + 24B AAD + 16B tag <= 1200B`.
pub const MAX_FEC_PROTECTED_CHUNK_BYTES: usize = MAX_MEDIA_PAYLOAD_BYTES - FEC_PARITY_META_BYTES;

/// Retransmit ring capacity for serving 1-RTT `MicroNack` requests.
pub const RETRANSMIT_RING_SLOTS: usize = 512;

/// IPv4 / IPv6 `DSCP CS4` (`0b100000 << 2 = 0x80`) Realtime Interactive Video QoS class.
pub const DSCP_CS4_TOS: u32 = 0x80;

/// Configures an OS `UdpSocket` with `DSCP CS4` (`0x80`) QoS marking and enlarged 2 MiB socket
/// buffers to absorb 4K/1080p60 keyframes without kernel drops.
pub fn configure_low_latency_udp_socket(socket: &UdpSocket) -> std::io::Result<()> {
    let sock_ref = SockRef::from(socket);
    let _ = sock_ref.set_send_buffer_size(2 * 1024 * 1024);
    let _ = sock_ref.set_recv_buffer_size(2 * 1024 * 1024);
    if socket.local_addr()?.is_ipv4() {
        let _ = sock_ref.set_tos(DSCP_CS4_TOS);
    }
    Ok(())
}

/// Single sealed wire datagram (`<= 1200` bytes) with its micro-pacer dispatch offset.
#[derive(Debug, Clone)]
pub struct PacedDatagram {
    pub packet_seq: u32,
    pub send_offset_us: u32,
    pub is_fec_parity: bool,
    pub bytes: Vec<u8>,
}

/// Metadata describing an outbound encoded media frame before fragmentation.
#[derive(Debug, Clone, Copy)]
pub struct OutboundFrameMeta {
    pub stream_id: StreamId,
    pub codec: WireCodecId,
    pub capture_pts_us: u64,
    pub is_idr: bool,
    pub is_config: bool,
    pub rotation: RotationQuadrant,
    pub mirror_horizontal: bool,
    pub clock_discontinuity: bool,
    pub enable_xor_fec: bool,
}

#[derive(Clone, Default)]
struct RetransmitSlot {
    seq: u32,
    valid: bool,
    bytes: Vec<u8>,
}

/// Fixed-capacity ring cache of sealed packets for O(1) 1-RTT `MicroNack` retransmission.
pub struct RetransmitCache {
    slots: Vec<RetransmitSlot>,
}

impl Default for RetransmitCache {
    fn default() -> Self {
        Self::new()
    }
}

impl RetransmitCache {
    /// Allocates a 512-slot packet retransmission ring.
    pub fn new() -> Self {
        Self {
            slots: vec![RetransmitSlot::default(); RETRANSMIT_RING_SLOTS],
        }
    }

    /// Stores a sealed wire datagram by `packet_seq`.
    pub fn insert(&mut self, packet_seq: u32, wire_bytes: &[u8]) {
        let idx = (packet_seq as usize) & (RETRANSMIT_RING_SLOTS - 1);
        let slot = &mut self.slots[idx];
        slot.seq = packet_seq;
        slot.valid = true;
        slot.bytes.clear();
        slot.bytes.extend_from_slice(wire_bytes);
    }

    /// Looks up a cached wire datagram by `packet_seq` for Micro-NACK retransmission.
    pub fn get(&self, packet_seq: u32) -> Option<&[u8]> {
        let idx = (packet_seq as usize) & (RETRANSMIT_RING_SLOTS - 1);
        let slot = &self.slots[idx];
        if slot.valid && slot.seq == packet_seq {
            Some(&slot.bytes)
        } else {
            None
        }
    }
}

/// Stateful encrypted packetizer, XOR FEC parity builder, and sub-millisecond IDR micro-pacer.
pub struct MediaPacketizer {
    session_tag: u16,
    sealer: StatelessMediaSealer,
    next_video_frame_id: u32,
    next_audio_frame_id: u32,
    idr_burst_spread_us: u32,
    retransmit_cache: RetransmitCache,
}

impl MediaPacketizer {
    /// Creates a new packetizer bound to `session_tag` and directional `sealer`.
    pub fn new(session_tag: u16, sealer: StatelessMediaSealer) -> Self {
        Self {
            session_tag,
            sealer,
            next_video_frame_id: 0,
            next_audio_frame_id: 0,
            idr_burst_spread_us: 3_000, // 3 ms default IDR micro-pacing window
            retransmit_cache: RetransmitCache::new(),
        }
    }

    /// Configures the sub-ms IDR burst pacing window (`2_000..=4_000` us recommended for Wi-Fi, `0` for USB).
    pub fn set_idr_burst_spread_us(&mut self, spread_us: u32) {
        self.idr_burst_spread_us = spread_us;
    }

    /// Fetches cached packets matching a `MicroNack` list.
    pub fn lookup_retransmits(&self, missing_seqs: &[u32]) -> Vec<Vec<u8>> {
        missing_seqs
            .iter()
            .filter_map(|&seq| self.retransmit_cache.get(seq).map(|b| b.to_vec()))
            .collect()
    }

    /// Fragments, XOR-FEC-protects, AEAD-seals, and micro-paces a single media access unit.
    ///
    /// Every emitted datagram is strictly `<= 1200` bytes (`24B AAD + payload + 16B AEAD tag`).
    pub fn packetize_frame(
        &mut self,
        meta: OutboundFrameMeta,
        frame_bytes: &[u8],
    ) -> Result<(u32, Vec<PacedDatagram>), TransportError> {
        if frame_bytes.is_empty() {
            return Err(TransportError::EmptyBitstream);
        }

        let chunk_cap = if meta.enable_xor_fec {
            MAX_FEC_PROTECTED_CHUNK_BYTES
        } else {
            MAX_MEDIA_PAYLOAD_BYTES
        };
        let chunks: Vec<&[u8]> = frame_bytes.chunks(chunk_cap).collect();
        let total_data_pkts = u16::try_from(chunks.len())
            .map_err(|_| TransportError::BitstreamTooLarge)?;

        let frame_id = match meta.stream_id {
            StreamId::Video => {
                let id = self.next_video_frame_id;
                self.next_video_frame_id = self.next_video_frame_id.wrapping_add(1);
                id
            }
            StreamId::Audio => {
                let id = self.next_audio_frame_id;
                self.next_audio_frame_id = self.next_audio_frame_id.wrapping_add(1);
                id
            }
        };

        let emit_fec = meta.enable_xor_fec && chunks.len() >= 2;
        let est_total_datagrams =
            chunks.len() + if emit_fec { chunks.len().div_ceil(FEC_BLOCK_MAX_DATA_PKTS) } else { 0 };
        let mut out = Vec::with_capacity(est_total_datagrams);

        // Micro-NACKs only ever reference video packet sequences. Audio uses an independent
        // sequence space, so caching it would overwrite video retransmit slots.
        let cache_for_nack = meta.stream_id == StreamId::Video;
        let should_pace = meta.is_idr && est_total_datagrams > 8 && self.idr_burst_spread_us > 0;

        let mut block_idx = 0usize;
        while block_idx < chunks.len() {
            let block_end = (block_idx + FEC_BLOCK_MAX_DATA_PKTS).min(chunks.len());
            let block_slice = &chunks[block_idx..block_end];

            let mut max_chunk_len = 0usize;
            for c in block_slice {
                max_chunk_len = max_chunk_len.max(c.len());
            }

            let mut xor_len: u16 = 0;
            let mut xor_buf = if emit_fec && block_slice.len() >= 2 {
                vec![0u8; max_chunk_len]
            } else {
                Vec::new()
            };

            for (offset, &chunk) in block_slice.iter().enumerate() {
                let pkt_idx = (block_idx + offset) as u16;
                let (roc, packet_seq) = self.sealer.next_seq(meta.stream_id as u8);

                if !xor_buf.is_empty() {
                    xor_len ^= chunk.len() as u16;
                    for (dst, &src) in xor_buf[..chunk.len()].iter_mut().zip(chunk.iter()) {
                        *dst ^= src;
                    }
                }

                let header = MediaPacketHeader {
                    session_tag: self.session_tag,
                    version: MEDIA_WIRE_VERSION,
                    is_idr: meta.is_idr,
                    is_config: meta.is_config,
                    is_fec_parity: false,
                    is_eof: (pkt_idx + 1) == total_data_pkts,
                    mirror_horizontal: meta.mirror_horizontal,
                    clock_discontinuity: meta.clock_discontinuity && pkt_idx == 0,
                    stream_id: meta.stream_id,
                    rotation: meta.rotation,
                    codec: meta.codec,
                    // Frame-level flag: one parity packet follows every full data block, so the
                    // receiver can map pkt_idx <-> packet_seq even for a lone final-block packet.
                    parity_present: emit_fec,
                    packet_seq,
                    frame_id,
                    pkt_idx,
                    total_data_pkts,
                    capture_pts_us: meta.capture_pts_us,
                };

                let wire = seal_datagram(&self.sealer, roc, &header, chunk)?;
                debug_assert!(wire.len() <= MAX_MEDIA_DATAGRAM_BYTES);
                if cache_for_nack {
                    self.retransmit_cache.insert(packet_seq, &wire);
                }

                let send_offset_us = compute_pace_offset_us(
                    should_pace,
                    out.len(),
                    est_total_datagrams,
                    self.idr_burst_spread_us,
                );
                out.push(PacedDatagram {
                    packet_seq,
                    send_offset_us,
                    is_fec_parity: false,
                    bytes: wire,
                });
            }

            if !xor_buf.is_empty() {
                let (roc, packet_seq) = self.sealer.next_seq(meta.stream_id as u8);
                let mut parity_plain = Vec::with_capacity(FEC_PARITY_META_BYTES + xor_buf.len());
                parity_plain.extend_from_slice(&(block_idx as u16).to_be_bytes());
                parity_plain.push(block_slice.len() as u8);
                parity_plain.push(0u8);
                parity_plain.extend_from_slice(&xor_len.to_be_bytes());
                parity_plain.extend_from_slice(&xor_buf);

                let parity_header = MediaPacketHeader {
                    session_tag: self.session_tag,
                    version: MEDIA_WIRE_VERSION,
                    is_idr: meta.is_idr,
                    is_config: meta.is_config,
                    is_fec_parity: true,
                    is_eof: false,
                    mirror_horizontal: meta.mirror_horizontal,
                    clock_discontinuity: false,
                    stream_id: meta.stream_id,
                    rotation: meta.rotation,
                    codec: meta.codec,
                    parity_present: true,
                    packet_seq,
                    frame_id,
                    pkt_idx: block_idx as u16,
                    total_data_pkts,
                    capture_pts_us: meta.capture_pts_us,
                };

                let wire = seal_datagram(&self.sealer, roc, &parity_header, &parity_plain)?;
                debug_assert!(wire.len() <= MAX_MEDIA_DATAGRAM_BYTES);
                if cache_for_nack {
                    self.retransmit_cache.insert(packet_seq, &wire);
                }

                let send_offset_us = compute_pace_offset_us(
                    should_pace,
                    out.len(),
                    est_total_datagrams,
                    self.idr_burst_spread_us,
                );
                out.push(PacedDatagram {
                    packet_seq,
                    send_offset_us,
                    is_fec_parity: true,
                    bytes: wire,
                });
            }

            block_idx = block_end;
        }

        Ok((frame_id, out))
    }
}

fn seal_datagram(
    sealer: &StatelessMediaSealer,
    roc: u32,
    header: &MediaPacketHeader,
    plaintext: &[u8],
) -> Result<Vec<u8>, TransportError> {
    if plaintext.len() > MAX_MEDIA_PAYLOAD_BYTES {
        return Err(TransportError::PayloadExceedsMtu(plaintext.len()));
    }
    let aad = header.encode();
    let mut wire = Vec::with_capacity(MEDIA_HEADER_BYTES + plaintext.len() + 16);
    wire.extend_from_slice(&aad);
    wire.extend_from_slice(plaintext);

    let tag = sealer.seal_in_place(
        header.stream_id as u8,
        roc,
        header.packet_seq,
        &aad,
        &mut wire[MEDIA_HEADER_BYTES..],
    )?;
    wire.extend_from_slice(&tag);
    Ok(wire)
}

#[inline]
fn compute_pace_offset_us(
    should_pace: bool,
    idx: usize,
    total: usize,
    spread_us: u32,
) -> u32 {
    if !should_pace || total <= 1 {
        return 0;
    }
    ((idx as u64 * spread_us as u64) / ((total - 1) as u64)) as u32
}
