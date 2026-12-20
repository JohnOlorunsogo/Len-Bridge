//! Stateless explicit-nonce AEAD (`AES-256-GCM` & `ChaCha20-Poly1305`), SRTP-style 32-bit
//! rollover counter (`ROC`), and 1024-packet sliding anti-replay window.

use aes_gcm::aead::{AeadInPlace, KeyInit};
use aes_gcm::{Aes256Gcm, Nonce as AesNonce, Tag as AesTag};
use chacha20poly1305::{ChaCha20Poly1305, Nonce as ChaChaNonce, Tag as ChaChaTag};
use serde::{Deserialize, Serialize};

use crate::CryptoError;

/// Exact AEAD authentication tag length in bytes.
pub const AEAD_TAG_LEN: usize = 16;

/// Supported stateless media AEAD cipher suites.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum MediaCipherSuite {
    /// Hardware-accelerated AES-256-GCM (ARMv8 Crypto Extensions / x86 AES-NI).
    Aes256Gcm,
    /// Software/SIMD ChaCha20-Poly1305 fallback.
    ChaCha20Poly1305,
}

/// Directional domain separator baked into byte 3 of the 96-bit AEAD nonce.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum MediaDirection {
    AndroidToMac = 0x01,
    MacToAndroid = 0x02,
}

/// Builds the exact 96-bit (`12-byte`) explicit AEAD nonce:
/// `[epoch: u16 (BE), stream_id: u8, direction: u8, roc: u32 (BE), packet_seq: u32 (BE)]`.
#[inline]
pub fn build_explicit_nonce(
    epoch: u16,
    stream_id: u8,
    direction: MediaDirection,
    roc: u32,
    packet_seq: u32,
) -> [u8; 12] {
    let mut nonce = [0u8; 12];
    nonce[0..2].copy_from_slice(&epoch.to_be_bytes());
    nonce[2] = stream_id;
    nonce[3] = direction as u8;
    nonce[4..8].copy_from_slice(&roc.to_be_bytes());
    nonce[8..12].copy_from_slice(&packet_seq.to_be_bytes());
    nonce
}

/// RFC 3711 (SRTP) 32-bit Rollover Counter (`ROC`) estimator that maps a 32-bit wire
/// `packet_seq` onto a monotonic 64-bit extended sequence index even across `u32::MAX` wraparound
/// and out-of-order UDP packet arrival.
#[derive(Debug, Clone)]
pub struct RocEstimator {
    initialized: bool,
    s_l: u32,
    roc: u32,
}

impl Default for RocEstimator {
    fn default() -> Self {
        Self::new()
    }
}

impl RocEstimator {
    /// Creates an uninitialized rollover counter starting at `roc = 0`.
    pub const fn new() -> Self {
        Self {
            initialized: false,
            s_l: 0,
            roc: 0,
        }
    }

    /// Estimates `(estimated_roc, extended_seq_u64)` without mutating state (safe before AEAD auth).
    pub fn estimate(&self, seq: u32) -> (u32, u64) {
        if !self.initialized {
            return (self.roc, ((self.roc as u64) << 32) | (seq as u64));
        }

        const HALF_U32: u64 = 1u64 << 31;
        let s_l = self.s_l as u64;
        let seq_u64 = seq as u64;
        let v = if s_l < HALF_U32 {
            if seq_u64 > s_l + HALF_U32 {
                self.roc.saturating_sub(1)
            } else {
                self.roc
            }
        } else if s_l >= seq_u64 + HALF_U32 {
            self.roc.wrapping_add(1)
        } else {
            self.roc
        };

        (v, ((v as u64) << 32) | (seq as u64))
    }

    /// Commits a verified `(estimated_roc, seq)` ONLY after AEAD tag verification succeeds.
    pub fn commit(&mut self, verified_roc: u32, seq: u32) {
        if !self.initialized {
            self.initialized = true;
            self.roc = verified_roc;
            self.s_l = seq;
            return;
        }
        if verified_roc > self.roc || (verified_roc == self.roc && seq > self.s_l) {
            self.roc = verified_roc;
            self.s_l = seq;
        }
    }

    /// Returns the current committed rollover counter.
    pub fn current_roc(&self) -> u32 {
        self.roc
    }
}

/// Number of packets tracked by [`ReplayWindow`].
///
/// A 1080p60/4K60 hardware IDR keyframe spans 75–165 UDP datagrams (plus FEC parity). A
/// Micro-NACK retransmit keeps its original `packet_seq` and typically arrives after the rest of
/// the keyframe, so the window must cover several whole keyframes or genuine retransmits are
/// rejected as `PacketTooOld` and the receiver stalls waiting for an IDR forever.
pub const REPLAY_WINDOW_PACKETS: u64 = 1024;

const REPLAY_WINDOW_WORDS: usize = (REPLAY_WINDOW_PACKETS / 64) as usize;

/// 1024-packet sliding bitmap anti-replay window (RFC 6479 style).
///
/// Bit `d` of the bitmap records whether `highest_seq - d` has been received.
///
/// Window state is checked before AEAD decryption and committed strictly AFTER AEAD tag
/// authentication succeeds so forged packets cannot advance the window.
#[derive(Debug, Clone, Default)]
pub struct ReplayWindow {
    initialized: bool,
    highest_seq: u64,
    bitmap: [u64; REPLAY_WINDOW_WORDS],
}

impl ReplayWindow {
    /// Creates an empty anti-replay window.
    pub const fn new() -> Self {
        Self {
            initialized: false,
            highest_seq: 0,
            bitmap: [0; REPLAY_WINDOW_WORDS],
        }
    }

    #[inline]
    fn bit(&self, diff: u64) -> bool {
        let word = (diff / 64) as usize;
        (self.bitmap[word] >> (diff % 64)) & 1 == 1
    }

    #[inline]
    fn set_bit(&mut self, diff: u64) {
        let word = (diff / 64) as usize;
        self.bitmap[word] |= 1u64 << (diff % 64);
    }

    /// Moves every recorded bit `shift` positions further from `highest_seq`.
    fn shift_older(&mut self, shift: u64) {
        if shift >= REPLAY_WINDOW_PACKETS {
            self.bitmap = [0; REPLAY_WINDOW_WORDS];
            return;
        }
        let word_shift = (shift / 64) as usize;
        let bit_shift = (shift % 64) as u32;
        for i in (0..REPLAY_WINDOW_WORDS).rev() {
            let mut val = 0u64;
            if i >= word_shift {
                let src = i - word_shift;
                val = self.bitmap[src] << bit_shift;
                if bit_shift > 0 && src >= 1 {
                    val |= self.bitmap[src - 1] >> (64 - bit_shift);
                }
            }
            self.bitmap[i] = val;
        }
    }

    /// Returns `Ok(())` if `ext_seq` is newer than the window floor and not yet seen.
    pub fn check(&self, ext_seq: u64) -> Result<(), CryptoError> {
        if !self.initialized || ext_seq > self.highest_seq {
            return Ok(());
        }
        let diff = self.highest_seq - ext_seq;
        if diff >= REPLAY_WINDOW_PACKETS {
            return Err(CryptoError::PacketTooOld);
        }
        if self.bit(diff) {
            return Err(CryptoError::ReplayDetected);
        }
        Ok(())
    }

    /// Marks `ext_seq` as received after successful AEAD tag verification.
    pub fn commit(&mut self, ext_seq: u64) {
        if !self.initialized {
            self.initialized = true;
            self.highest_seq = ext_seq;
            self.bitmap = [0; REPLAY_WINDOW_WORDS];
            self.set_bit(0);
            return;
        }
        if ext_seq > self.highest_seq {
            self.shift_older(ext_seq - self.highest_seq);
            self.highest_seq = ext_seq;
            self.set_bit(0);
        } else {
            let diff = self.highest_seq - ext_seq;
            if diff < REPLAY_WINDOW_PACKETS {
                self.set_bit(diff);
            }
        }
    }
}

enum CipherBackend {
    Aes(Box<Aes256Gcm>),
    ChaCha(Box<ChaCha20Poly1305>),
}

/// Stateless explicit-nonce AEAD sealer for outbound UDP/USB media packets.
pub struct StatelessMediaSealer {
    suite: MediaCipherSuite,
    backend: CipherBackend,
    epoch: u16,
    direction: MediaDirection,
    /// Independent extended sequence space per `stream_id` (video and audio never share one), so
    /// interleaved audio never inflates the video sequence gap seen by the receiver's replay window.
    next_ext_seq: [u64; 8],
}

impl StatelessMediaSealer {
    /// Creates a new outbound media packet sealer for a 32-byte directional key.
    pub fn new(
        suite: MediaCipherSuite,
        key: &[u8; 32],
        epoch: u16,
        direction: MediaDirection,
    ) -> Self {
        let backend = match suite {
            MediaCipherSuite::Aes256Gcm => {
                CipherBackend::Aes(Box::new(Aes256Gcm::new_from_slice(key).expect("32B key")))
            }
            MediaCipherSuite::ChaCha20Poly1305 => CipherBackend::ChaCha(Box::new(
                ChaCha20Poly1305::new_from_slice(key).expect("32B key"),
            )),
        };
        Self {
            suite,
            backend,
            epoch,
            direction,
            next_ext_seq: [0; 8],
        }
    }

    /// Overrides the next 64-bit extended packet sequence of `stream_id` (primarily for rollover
    /// unit testing).
    pub fn set_next_extended_seq(&mut self, stream_id: u8, ext_seq: u64) {
        self.next_ext_seq[(stream_id & 0x07) as usize] = ext_seq;
    }

    /// Allocates the next `(roc, packet_seq)` pair of `stream_id` monotonically.
    ///
    /// The nonce embeds `stream_id`, so independent per-stream counters never reuse a nonce.
    pub fn next_seq(&mut self, stream_id: u8) -> (u32, u32) {
        let slot = &mut self.next_ext_seq[(stream_id & 0x07) as usize];
        let ext = *slot;
        *slot = slot.wrapping_add(1);
        let roc = (ext >> 32) as u32;
        let seq = (ext & 0xFFFF_FFFF) as u32;
        (roc, seq)
    }

    /// Returns the active cipher suite.
    pub fn suite(&self) -> MediaCipherSuite {
        self.suite
    }

    /// Returns the active key epoch.
    pub fn epoch(&self) -> u16 {
        self.epoch
    }

    /// Encrypts `payload` in-place using `aad` (the 24-byte cleartext media header) and returns
    /// the 16-byte authentication tag.
    pub fn seal_in_place(
        &self,
        stream_id: u8,
        roc: u32,
        packet_seq: u32,
        aad: &[u8],
        payload: &mut [u8],
    ) -> Result<[u8; AEAD_TAG_LEN], CryptoError> {
        let nonce_bytes = build_explicit_nonce(self.epoch, stream_id, self.direction, roc, packet_seq);
        let mut tag_out = [0u8; AEAD_TAG_LEN];
        match &self.backend {
            CipherBackend::Aes(cipher) => {
                let tag = cipher
                    .encrypt_in_place_detached(AesNonce::from_slice(&nonce_bytes), aad, payload)
                    .map_err(|_| CryptoError::AeadAuthenticationFailed)?;
                tag_out.copy_from_slice(tag.as_slice());
            }
            CipherBackend::ChaCha(cipher) => {
                let tag = cipher
                    .encrypt_in_place_detached(ChaChaNonce::from_slice(&nonce_bytes), aad, payload)
                    .map_err(|_| CryptoError::AeadAuthenticationFailed)?;
                tag_out.copy_from_slice(tag.as_slice());
            }
        }
        Ok(tag_out)
    }
}

/// Stateless explicit-nonce AEAD opener with per-stream SRTP ROC estimation and 1024-packet
/// anti-replay protection. Tolerates arbitrary packet loss and reordering on Wi-Fi UDP.
pub struct StatelessMediaOpener {
    suite: MediaCipherSuite,
    backend: CipherBackend,
    epoch: u16,
    direction: MediaDirection,
    roc_by_stream: [RocEstimator; 8],
    replay_by_stream: [ReplayWindow; 8],
}

impl StatelessMediaOpener {
    /// Creates a new inbound media packet opener for a 32-byte directional key.
    pub fn new(
        suite: MediaCipherSuite,
        key: &[u8; 32],
        epoch: u16,
        direction: MediaDirection,
    ) -> Self {
        let backend = match suite {
            MediaCipherSuite::Aes256Gcm => {
                CipherBackend::Aes(Box::new(Aes256Gcm::new_from_slice(key).expect("32B key")))
            }
            MediaCipherSuite::ChaCha20Poly1305 => CipherBackend::ChaCha(Box::new(
                ChaCha20Poly1305::new_from_slice(key).expect("32B key"),
            )),
        };
        Self {
            suite,
            backend,
            epoch,
            direction,
            roc_by_stream: std::array::from_fn(|_| RocEstimator::new()),
            replay_by_stream: std::array::from_fn(|_| ReplayWindow::new()),
        }
    }

    /// Returns the active cipher suite.
    pub fn suite(&self) -> MediaCipherSuite {
        self.suite
    }

    /// Returns the active key epoch.
    pub fn epoch(&self) -> u16 {
        self.epoch
    }

    /// Verifies anti-replay eligibility, authenticates `aad` + `ciphertext` + `tag`, decrypts
    /// `ciphertext` in-place, and commits the ROC + anti-replay window ONLY on valid authentication.
    ///
    /// Note: NACK-retransmitted packets keep their original `packet_seq`, so if the original
    /// packet was genuinely lost it is NOT in the `ReplayWindow` and opens cleanly; if both the
    /// delayed original and the NACK retransmit arrive, the second copy is cleanly rejected as
    /// `ReplayDetected`!
    pub fn open_in_place(
        &mut self,
        stream_id: u8,
        packet_seq: u32,
        aad: &[u8],
        ciphertext: &mut [u8],
        tag: &[u8; AEAD_TAG_LEN],
    ) -> Result<u64, CryptoError> {
        let stream_slot = (stream_id & 0x07) as usize;
        let (est_roc, ext_seq) = self.roc_by_stream[stream_slot].estimate(packet_seq);
        self.replay_by_stream[stream_slot].check(ext_seq)?;

        let nonce_bytes =
            build_explicit_nonce(self.epoch, stream_id, self.direction, est_roc, packet_seq);
        match &self.backend {
            CipherBackend::Aes(cipher) => {
                cipher
                    .decrypt_in_place_detached(
                        AesNonce::from_slice(&nonce_bytes),
                        aad,
                        ciphertext,
                        AesTag::from_slice(tag),
                    )
                    .map_err(|_| CryptoError::AeadAuthenticationFailed)?;
            }
            CipherBackend::ChaCha(cipher) => {
                cipher
                    .decrypt_in_place_detached(
                        ChaChaNonce::from_slice(&nonce_bytes),
                        aad,
                        ciphertext,
                        ChaChaTag::from_slice(tag),
                    )
                    .map_err(|_| CryptoError::AeadAuthenticationFailed)?;
            }
        }

        self.roc_by_stream[stream_slot].commit(est_roc, packet_seq);
        self.replay_by_stream[stream_slot].commit(ext_seq);
        Ok(ext_seq)
    }
}
