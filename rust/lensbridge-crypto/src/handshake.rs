//! Noise_XXpsk3 pairing, Noise_IK 1-RTT reconnect (with XX fallback), and HKDF media key derivation.

use hkdf::Hkdf;
use rand::RngCore;
use sha2::Sha256;
use zeroize::Zeroize;

use crate::{
    CryptoError, NOISE_FALLBACK_XX_PATTERN, NOISE_IK_PATTERN, NOISE_PAIRING_PATTERN,
    StaticIdentity,
};

/// Directional stateless AEAD media keys derived from a completed Noise handshake.
#[derive(Clone, Zeroize)]
pub struct DirectionalMediaKeys {
    pub android_to_mac_key: [u8; 32],
    pub mac_to_android_key: [u8; 32],
    pub rekey_master_secret: [u8; 32],
    #[zeroize(skip)]
    pub session_tag: u16,
    #[zeroize(skip)]
    pub epoch: u16,
}

impl DirectionalMediaKeys {
    /// Derives initial directional media keys (`epoch = 1`) from the 32-byte Noise transcript
    /// `handshake_hash` (channel binding) and the 32-byte encrypted `media_seed` exchanged inside
    /// the authenticated Noise handshake.
    pub fn derive_initial(handshake_hash: &[u8; 32], media_seed: &[u8; 32]) -> Self {
        Self::derive_for_epoch(handshake_hash, media_seed, 1, b"lensbridge-media-v1-init")
    }

    /// Derives rotated directional keys and a fresh non-zero `session_tag` for `new_epoch`.
    pub fn rekey(&self, new_epoch: u16, rekey_salt: &[u8]) -> Self {
        let mut salt32 = [0u8; 32];
        let copy_len = rekey_salt.len().min(32);
        salt32[..copy_len].copy_from_slice(&rekey_salt[..copy_len]);
        Self::derive_for_epoch(
            &salt32,
            &self.rekey_master_secret,
            new_epoch,
            b"lensbridge-media-v1-rekey",
        )
    }

    fn derive_for_epoch(
        channel_binding_salt: &[u8; 32],
        secret_ikm: &[u8; 32],
        epoch: u16,
        domain_label: &[u8],
    ) -> Self {
        let hk = Hkdf::<Sha256>::new(Some(channel_binding_salt), secret_ikm);

        let mut okm = [0u8; 98];
        let mut info = Vec::with_capacity(domain_label.len() + 10);
        info.extend_from_slice(domain_label);
        info.extend_from_slice(b":epoch=");
        info.extend_from_slice(&epoch.to_be_bytes());
        hk.expand(&info, &mut okm)
            .expect("98 bytes is within HKDF-SHA256 output limit");

        let mut android_to_mac_key = [0u8; 32];
        let mut mac_to_android_key = [0u8; 32];
        let mut rekey_master_secret = [0u8; 32];
        android_to_mac_key.copy_from_slice(&okm[0..32]);
        mac_to_android_key.copy_from_slice(&okm[32..64]);
        rekey_master_secret.copy_from_slice(&okm[64..96]);
        let mut session_tag = u16::from_be_bytes([okm[96], okm[97]]);
        if session_tag == 0 {
            session_tag = 0x4C42;
        }
        okm.zeroize();

        Self {
            android_to_mac_key,
            mac_to_android_key,
            rekey_master_secret,
            session_tag,
            epoch,
        }
    }
}

/// Result of a mutually authenticated Noise control-plane handshake.
pub struct CompletedHandshake {
    pub remote_static_public: [u8; 32],
    pub handshake_hash: [u8; 32],
    pub control_transport: snow::TransportState,
    pub media_keys: DirectionalMediaKeys,
}

/// Largest plaintext one Noise transport message can carry (65535-byte message, 16-byte tag).
pub const MAX_CONTROL_PLAINTEXT: usize = 65_535 - 16;

/// Encrypts and authenticates control-plane messages with the Noise transport keys from a
/// completed handshake (ChaChaPoly, implicit in-order nonces: one message per TCP frame).
///
/// Sending and receiving use independent nonces, so a reader thread and a writer thread can
/// share one cipher; the mutex is held only while a message is processed.
pub struct ControlCipher {
    state: std::sync::Mutex<snow::TransportState>,
}

impl ControlCipher {
    /// Wraps the transport state from [`CompletedHandshake::control_transport`].
    pub fn new(transport: snow::TransportState) -> Self {
        Self {
            state: std::sync::Mutex::new(transport),
        }
    }

    /// Encrypts one control message (at most [`MAX_CONTROL_PLAINTEXT`] bytes).
    pub fn seal(&self, plaintext: &[u8]) -> Result<Vec<u8>, CryptoError> {
        if plaintext.len() > MAX_CONTROL_PLAINTEXT {
            return Err(CryptoError::Noise("control message too large".into()));
        }
        let mut out = vec![0u8; plaintext.len() + 16];
        let n = self
            .state
            .lock()
            .map_err(|_| CryptoError::Noise("control cipher poisoned".into()))?
            .write_message(plaintext, &mut out)
            .map_err(|e| CryptoError::Noise(e.to_string()))?;
        out.truncate(n);
        Ok(out)
    }

    /// Decrypts the next control message. Any failure (tampering, replay, reordering or a
    /// truncated stream) is fatal for the connection: the nonce sequence cannot recover.
    pub fn open(&self, ciphertext: &[u8]) -> Result<Vec<u8>, CryptoError> {
        let mut out = vec![0u8; ciphertext.len()];
        let n = self
            .state
            .lock()
            .map_err(|_| CryptoError::Noise("control cipher poisoned".into()))?
            .read_message(ciphertext, &mut out)
            .map_err(|_| CryptoError::HandshakeAuthenticationFailed)?;
        out.truncate(n);
        Ok(out)
    }
}

/// Generates a fresh 256-bit random media seed to carry inside the encrypted Noise handshake.
pub fn generate_media_seed() -> [u8; 32] {
    let mut seed = [0u8; 32];
    rand::thread_rng().fill_bytes(&mut seed);
    seed
}

/// Stateful wrapper around `snow::HandshakeState` over reliable TCP/USB control channels.
pub struct NoiseControlHandshake {
    state: snow::HandshakeState,
}

impl NoiseControlHandshake {
    /// Android initiator for first-time QR pairing (`Noise_XXpsk3_25519_ChaChaPoly_BLAKE2s`).
    pub fn new_pairing_initiator(
        local: &StaticIdentity,
        psk: &[u8; 32],
    ) -> Result<Self, CryptoError> {
        let state = snow::Builder::new(
            NOISE_PAIRING_PATTERN
                .parse()
                .map_err(|e: snow::Error| CryptoError::Noise(e.to_string()))?,
        )
        .local_private_key(local.private_key())
        .psk(3, psk)
        .build_initiator()
        .map_err(|e| CryptoError::Noise(e.to_string()))?;
        Ok(Self { state })
    }

    /// macOS responder for first-time QR pairing (`Noise_XXpsk3_25519_ChaChaPoly_BLAKE2s`).
    pub fn new_pairing_responder(
        local: &StaticIdentity,
        psk: &[u8; 32],
    ) -> Result<Self, CryptoError> {
        let state = snow::Builder::new(
            NOISE_PAIRING_PATTERN
                .parse()
                .map_err(|e: snow::Error| CryptoError::Noise(e.to_string()))?,
        )
        .local_private_key(local.private_key())
        .psk(3, psk)
        .build_responder()
        .map_err(|e| CryptoError::Noise(e.to_string()))?;
        Ok(Self { state })
    }

    /// 1-RTT trusted reconnect initiator (`Noise_IK_25519_ChaChaPoly_BLAKE2s`).
    pub fn new_ik_initiator(
        local: &StaticIdentity,
        pinned_remote_public: &[u8; 32],
    ) -> Result<Self, CryptoError> {
        let state = snow::Builder::new(
            NOISE_IK_PATTERN
                .parse()
                .map_err(|e: snow::Error| CryptoError::Noise(e.to_string()))?,
        )
        .local_private_key(local.private_key())
        .remote_public_key(pinned_remote_public)
        .build_initiator()
        .map_err(|e| CryptoError::Noise(e.to_string()))?;
        Ok(Self { state })
    }

    /// 1-RTT trusted reconnect responder (`Noise_IK_25519_ChaChaPoly_BLAKE2s`).
    pub fn new_ik_responder(local: &StaticIdentity) -> Result<Self, CryptoError> {
        let state = snow::Builder::new(
            NOISE_IK_PATTERN
                .parse()
                .map_err(|e: snow::Error| CryptoError::Noise(e.to_string()))?,
        )
        .local_private_key(local.private_key())
        .build_responder()
        .map_err(|e| CryptoError::Noise(e.to_string()))?;
        Ok(Self { state })
    }

    /// Fallback `Noise_XX` initiator when a pinned remote static key has rotated (`IK` rejected).
    pub fn new_xx_fallback_initiator(local: &StaticIdentity) -> Result<Self, CryptoError> {
        let state = snow::Builder::new(
            NOISE_FALLBACK_XX_PATTERN
                .parse()
                .map_err(|e: snow::Error| CryptoError::Noise(e.to_string()))?,
        )
        .local_private_key(local.private_key())
        .build_initiator()
        .map_err(|e| CryptoError::Noise(e.to_string()))?;
        Ok(Self { state })
    }

    /// Fallback `Noise_XX` responder when `IK` message 1 fails to decrypt due to key rotation.
    pub fn new_xx_fallback_responder(local: &StaticIdentity) -> Result<Self, CryptoError> {
        let state = snow::Builder::new(
            NOISE_FALLBACK_XX_PATTERN
                .parse()
                .map_err(|e: snow::Error| CryptoError::Noise(e.to_string()))?,
        )
        .local_private_key(local.private_key())
        .build_responder()
        .map_err(|e| CryptoError::Noise(e.to_string()))?;
        Ok(Self { state })
    }

    /// Returns `true` once all handshake messages have been exchanged.
    /// The peer's static public key, once a handshake message carrying it has been read
    /// (after message 1 for an `IK` responder).
    pub fn remote_static(&self) -> Option<[u8; 32]> {
        let slice = self.state.get_remote_static()?;
        let mut key = [0u8; 32];
        if slice.len() != 32 {
            return None;
        }
        key.copy_from_slice(slice);
        Some(key)
    }

    pub fn is_finished(&self) -> bool {
        self.state.is_handshake_finished()
    }

    /// Produces the next outbound handshake message with optional encrypted payload.
    pub fn write_message(&mut self, payload: &[u8]) -> Result<Vec<u8>, CryptoError> {
        let mut buf = vec![0u8; payload.len() + 256];
        let n = self
            .state
            .write_message(payload, &mut buf)
            .map_err(|e| CryptoError::Noise(e.to_string()))?;
        buf.truncate(n);
        Ok(buf)
    }

    /// Processes an inbound handshake message and returns any embedded payload.
    pub fn read_message(&mut self, incoming: &[u8]) -> Result<Vec<u8>, CryptoError> {
        let mut buf = vec![0u8; incoming.len() + 256];
        let n = self
            .state
            .read_message(incoming, &mut buf)
            .map_err(|_| CryptoError::HandshakeAuthenticationFailed)?;
        buf.truncate(n);
        Ok(buf)
    }

    /// Attempts to read an `IK` initiator hello; if decryption fails because the host rotated
    /// its static key, signals [`CryptoError::IkFallbackRequired`] so both peers drop cleanly
    /// to `XX` fallback + re-verification.
    pub fn read_ik_initial_or_signal_fallback(
        &mut self,
        incoming: &[u8],
    ) -> Result<Vec<u8>, CryptoError> {
        let mut buf = vec![0u8; incoming.len() + 256];
        match self.state.read_message(incoming, &mut buf) {
            Ok(n) => {
                buf.truncate(n);
                Ok(buf)
            }
            Err(_) => Err(CryptoError::IkFallbackRequired),
        }
    }

    /// Finalizes the completed handshake into a reliable control `TransportState` and derives
    /// directional stateless media AEAD keys bound to `handshake_hash` and `media_seed`.
    pub fn into_completed(
        self,
        media_seed: &[u8; 32],
        expected_remote_static: Option<&[u8; 32]>,
    ) -> Result<CompletedHandshake, CryptoError> {
        if !self.state.is_handshake_finished() {
            return Err(CryptoError::HandshakeIncomplete);
        }

        let remote_slice = self
            .state
            .get_remote_static()
            .ok_or(CryptoError::MissingRemoteStaticKey)?;
        if remote_slice.len() != 32 {
            return Err(CryptoError::InvalidKeyLength);
        }
        let mut remote_static_public = [0u8; 32];
        remote_static_public.copy_from_slice(remote_slice);

        if let Some(pinned) = expected_remote_static {
            if &remote_static_public != pinned {
                return Err(CryptoError::RemoteStaticKeyMismatch);
            }
        }

        let hash_slice = self.state.get_handshake_hash();
        let mut handshake_hash = [0u8; 32];
        let copy_len = hash_slice.len().min(32);
        handshake_hash[..copy_len].copy_from_slice(&hash_slice[..copy_len]);

        let control_transport = self
            .state
            .into_transport_mode()
            .map_err(|e| CryptoError::Noise(e.to_string()))?;

        let media_keys = DirectionalMediaKeys::derive_initial(&handshake_hash, media_seed);

        Ok(CompletedHandshake {
            remote_static_public,
            handshake_hash,
            control_transport,
            media_keys,
        })
    }
}
