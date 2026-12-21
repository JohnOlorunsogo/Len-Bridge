//! Static X25519 identities and QR pairing payload serialization.

use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use rand::RngCore;
use serde::{Deserialize, Serialize};
use zeroize::{Zeroize, ZeroizeOnDrop};

use crate::{CryptoError, NOISE_PAIRING_PATTERN};

/// URI prefix encoded inside the macOS pairing QR code.
pub const QR_URI_PREFIX: &str = "lensbridge://pair?d=";

/// X25519 static keypair used for Noise mutual authentication.
#[derive(Clone, Zeroize, ZeroizeOnDrop)]
pub struct StaticIdentity {
    private_key: [u8; 32],
    #[zeroize(skip)]
    public_key: [u8; 32],
}

impl StaticIdentity {
    /// Generates a fresh random X25519 static keypair.
    pub fn generate() -> Result<Self, CryptoError> {
        let builder = snow::Builder::new(
            NOISE_PAIRING_PATTERN
                .parse()
                .map_err(|e: snow::Error| CryptoError::Noise(e.to_string()))?,
        );
        let kp = builder
            .generate_keypair()
            .map_err(|e| CryptoError::Noise(e.to_string()))?;
        Self::from_slices(&kp.private, &kp.public)
    }

    /// Reconstructs an identity from 32-byte private and public key slices.
    pub fn from_slices(private: &[u8], public: &[u8]) -> Result<Self, CryptoError> {
        if private.len() != 32 || public.len() != 32 {
            return Err(CryptoError::InvalidKeyLength);
        }
        let mut private_key = [0u8; 32];
        let mut public_key = [0u8; 32];
        private_key.copy_from_slice(private);
        public_key.copy_from_slice(public);
        Ok(Self {
            private_key,
            public_key,
        })
    }

    /// Returns the 32-byte X25519 private key.
    pub fn private_key(&self) -> &[u8; 32] {
        &self.private_key
    }

    /// Returns the 32-byte X25519 public key.
    pub fn public_key(&self) -> &[u8; 32] {
        &self.public_key
    }

    /// Encodes the public key as URL-safe unpadded Base64.
    pub fn public_key_b64(&self) -> String {
        URL_SAFE_NO_PAD.encode(self.public_key)
    }

    /// Short 8-hex-character fingerprint of the public key for UI display and mDNS TXT.
    pub fn public_fingerprint(&self) -> String {
        public_key_fingerprint(&self.public_key)
    }
}

/// Ephemeral QR code pairing payload binding the macOS static key, 256-bit PSK,
/// and direct LAN/BLE bootstrap endpoints.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct QrPairingPayload {
    pub version: u8,
    pub host_name: String,
    pub host_static_pub_b64: String,
    pub psk_b64: String,
    pub control_port: u16,
    pub candidate_ips: Vec<String>,
    pub ble_service_uuid: String,
    pub expires_unix_sec: u64,
}

impl QrPairingPayload {
    /// Creates a new QR pairing payload with a fresh 256-bit random PSK.
    pub fn new_random_psk(
        host_name: impl Into<String>,
        host_public_key: &[u8; 32],
        control_port: u16,
        candidate_ips: Vec<String>,
        ble_service_uuid: impl Into<String>,
        expires_unix_sec: u64,
    ) -> (Self, [u8; 32]) {
        let mut psk = [0u8; 32];
        rand::thread_rng().fill_bytes(&mut psk);
        let payload = Self {
            version: 1,
            host_name: host_name.into(),
            host_static_pub_b64: URL_SAFE_NO_PAD.encode(host_public_key),
            psk_b64: URL_SAFE_NO_PAD.encode(psk),
            control_port,
            candidate_ips,
            ble_service_uuid: ble_service_uuid.into(),
            expires_unix_sec,
        };
        (payload, psk)
    }

    /// Encodes this payload into a compact `lensbridge://pair?d=<base64url>` URI.
    pub fn to_qr_uri(&self) -> Result<String, CryptoError> {
        let json = serde_json::to_vec(self)
            .map_err(|e| CryptoError::Serialization(e.to_string()))?;
        Ok(format!("{QR_URI_PREFIX}{}", URL_SAFE_NO_PAD.encode(json)))
    }

    /// Parses and validates a `lensbridge://pair?d=<base64url>` URI against `now_unix_sec`.
    pub fn from_qr_uri(uri: &str, now_unix_sec: u64) -> Result<Self, CryptoError> {
        let encoded = uri
            .strip_prefix(QR_URI_PREFIX)
            .ok_or_else(|| CryptoError::InvalidQrPayload("missing lensbridge://pair prefix".into()))?;
        let raw = URL_SAFE_NO_PAD
            .decode(encoded)
            .map_err(|e| CryptoError::InvalidQrPayload(e.to_string()))?;
        let payload: Self = serde_json::from_slice(&raw)
            .map_err(|e| CryptoError::InvalidQrPayload(e.to_string()))?;
        if payload.version != 1 {
            return Err(CryptoError::InvalidQrPayload(format!(
                "unsupported QR protocol version {}",
                payload.version
            )));
        }
        if now_unix_sec > payload.expires_unix_sec {
            return Err(CryptoError::QrPayloadExpired);
        }
        // Validate embedded 32-byte key and PSK lengths immediately.
        let _ = payload.decode_host_public_key()?;
        let _ = payload.decode_psk()?;
        Ok(payload)
    }

    /// Decodes the 32-byte macOS X25519 static public key.
    pub fn decode_host_public_key(&self) -> Result<[u8; 32], CryptoError> {
        decode_exact_32(&self.host_static_pub_b64)
    }

    /// Decodes the 32-byte ephemeral Noise PSK.
    pub fn decode_psk(&self) -> Result<[u8; 32], CryptoError> {
        decode_exact_32(&self.psk_b64)
    }
}

/// Helper decoding a 32-byte Base64URL string into a fixed array.
/// Short 8-hex-character SHA-256 fingerprint of an X25519 public key, as shown on both
/// devices' pairing screens.
pub fn public_key_fingerprint(public_key: &[u8; 32]) -> String {
    use sha2::{Digest, Sha256};
    let digest = Sha256::digest(public_key);
    format!(
        "{:02x}{:02x}{:02x}{:02x}",
        digest[0], digest[1], digest[2], digest[3]
    )
}

pub fn decode_exact_32(b64: &str) -> Result<[u8; 32], CryptoError> {
    let bytes = URL_SAFE_NO_PAD
        .decode(b64)
        .map_err(|_| CryptoError::InvalidKeyLength)?;
    if bytes.len() != 32 {
        return Err(CryptoError::InvalidKeyLength);
    }
    let mut out = [0u8; 32];
    out.copy_from_slice(&bytes);
    Ok(out)
}
