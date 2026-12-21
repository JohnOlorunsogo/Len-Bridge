//! LensBridge cryptographic pairing (`Noise_XXpsk3` / `Noise_IK`), HKDF directional key
//! derivation, and stateless explicit-nonce media AEAD.

pub mod aead;
pub mod handshake;
pub mod identity;

pub use aead::{
    AEAD_TAG_LEN, MediaCipherSuite, MediaDirection, REPLAY_WINDOW_PACKETS, ReplayWindow, RocEstimator,
    StatelessMediaOpener, StatelessMediaSealer, build_explicit_nonce,
};
pub use handshake::{
    CompletedHandshake, ControlCipher, DirectionalMediaKeys, MAX_CONTROL_PLAINTEXT,
    NoiseControlHandshake, generate_media_seed,
};
pub use identity::{
    QR_URI_PREFIX, QrPairingPayload, StaticIdentity, decode_exact_32, public_key_fingerprint,
};

use thiserror::Error;

/// Noise handshake pattern for QR-authenticated initial pairing (binds 256-bit QR PSK at msg 3).
pub const NOISE_PAIRING_PATTERN: &str = "Noise_XXpsk3_25519_ChaChaPoly_BLAKE2s";

/// Noise handshake pattern for 1-RTT reconnect with pinned static keys.
pub const NOISE_IK_PATTERN: &str = "Noise_IK_25519_ChaChaPoly_BLAKE2s";

/// Noise fallback pattern when pinned static keys have rotated (`IK` fails msg 1).
pub const NOISE_FALLBACK_XX_PATTERN: &str = "Noise_XX_25519_ChaChaPoly_BLAKE2s";

/// Cryptographic and framing authentication errors.
#[derive(Debug, Error, PartialEq, Eq)]
pub enum CryptoError {
    #[error("invalid cryptographic key length (expected 32 bytes)")]
    InvalidKeyLength,
    #[error("invalid QR pairing payload: {0}")]
    InvalidQrPayload(String),
    #[error("QR pairing payload has expired")]
    QrPayloadExpired,
    #[error("serialization failure: {0}")]
    Serialization(String),
    #[error("Noise protocol failure: {0}")]
    Noise(String),
    #[error("Noise handshake authentication failed (MITM or wrong PSK)")]
    HandshakeAuthenticationFailed,
    #[error("Noise IK message 1 failed; XX fallback handshake required")]
    IkFallbackRequired,
    #[error("Noise handshake is not yet complete")]
    HandshakeIncomplete,
    #[error("remote static public key missing after handshake")]
    MissingRemoteStaticKey,
    #[error("remote static public key does not match pinned device key")]
    RemoteStaticKeyMismatch,
    #[error("AEAD payload or AAD header authentication failed")]
    AeadAuthenticationFailed,
    #[error("duplicate media packet sequence rejected by anti-replay window")]
    ReplayDetected,
    #[error("media packet sequence older than 64-packet anti-replay window")]
    PacketTooOld,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn qr_payload_roundtrip_and_expiry_enforcement() {
        let mac_id = StaticIdentity::generate().unwrap();
        let (qr, psk) = QrPairingPayload::new_random_psk(
            "John's MacBook Pro",
            mac_id.public_key(),
            55501,
            vec!["192.168.1.42".into(), "10.0.0.8".into()],
            "7B93E100-5C4F-4E9B-8A1A-4C454E534252",
            2_000_000_000,
        );
        let uri = qr.to_qr_uri().unwrap();
        assert!(uri.starts_with(QR_URI_PREFIX));

        let parsed = QrPairingPayload::from_qr_uri(&uri, 1_999_999_900).unwrap();
        assert_eq!(parsed, qr);
        assert_eq!(&parsed.decode_host_public_key().unwrap(), mac_id.public_key());
        assert_eq!(parsed.decode_psk().unwrap(), psk);

        assert_eq!(
            QrPairingPayload::from_qr_uri(&uri, 2_000_000_001),
            Err(CryptoError::QrPayloadExpired)
        );
    }

    #[test]
    fn noise_xxpsk3_pairing_derives_matching_keys_and_rejects_wrong_psk_mitm() {
        let android_id = StaticIdentity::generate().unwrap();
        let mac_id = StaticIdentity::generate().unwrap();
        let psk = [0x5Au8; 32];
        let media_seed = generate_media_seed();

        let mut initiator =
            NoiseControlHandshake::new_pairing_initiator(&android_id, &psk).unwrap();
        let mut responder = NoiseControlHandshake::new_pairing_responder(&mac_id, &psk).unwrap();

        let msg1 = initiator.write_message(b"").unwrap();
        let _ = responder.read_message(&msg1).unwrap();

        let msg2 = responder.write_message(b"").unwrap();
        let _ = initiator.read_message(&msg2).unwrap();

        // Message 3 carries the 32-byte media_seed encrypted under ee + es + se + psk.
        let msg3 = initiator.write_message(&media_seed).unwrap();
        let recv_seed = responder.read_message(&msg3).unwrap();
        assert_eq!(recv_seed.as_slice(), &media_seed);

        let mut recv_seed_arr = [0u8; 32];
        recv_seed_arr.copy_from_slice(&recv_seed);

        let android_done = initiator
            .into_completed(&media_seed, Some(mac_id.public_key()))
            .unwrap();
        let mac_done = responder
            .into_completed(&recv_seed_arr, None)
            .unwrap();

        assert_eq!(&android_done.remote_static_public, mac_id.public_key());
        assert_eq!(&mac_done.remote_static_public, android_id.public_key());
        assert_eq!(
            android_done.media_keys.android_to_mac_key,
            mac_done.media_keys.android_to_mac_key
        );
        assert_eq!(
            android_done.media_keys.mac_to_android_key,
            mac_done.media_keys.mac_to_android_key
        );
        assert_ne!(
            android_done.media_keys.android_to_mac_key,
            android_done.media_keys.mac_to_android_key
        );
        assert_eq!(
            android_done.media_keys.session_tag,
            mac_done.media_keys.session_tag
        );

        // Verify wrong PSK (MITM attacker without QR scan) fails authentication at msg 3.
        let wrong_psk = [0x99u8; 32];
        let mut mitm_init =
            NoiseControlHandshake::new_pairing_initiator(&android_id, &wrong_psk).unwrap();
        let mut honest_resp = NoiseControlHandshake::new_pairing_responder(&mac_id, &psk).unwrap();
        let m1 = mitm_init.write_message(b"").unwrap();
        honest_resp.read_message(&m1).unwrap();
        let m2 = honest_resp.write_message(b"").unwrap();
        mitm_init.read_message(&m2).unwrap();
        let m3 = mitm_init.write_message(&media_seed).unwrap();
        assert_eq!(
            honest_resp.read_message(&m3),
            Err(CryptoError::HandshakeAuthenticationFailed)
        );
    }

    #[test]
    fn noise_ik_1rtt_reconnect_and_rotated_key_xx_fallback() {
        let android_id = StaticIdentity::generate().unwrap();
        let mac_id = StaticIdentity::generate().unwrap();
        let seed = generate_media_seed();

        let mut init = NoiseControlHandshake::new_ik_initiator(&android_id, mac_id.public_key()).unwrap();
        let mut resp = NoiseControlHandshake::new_ik_responder(&mac_id).unwrap();

        let msg1 = init.write_message(&seed).unwrap();
        let recv_seed = resp.read_ik_initial_or_signal_fallback(&msg1).unwrap();
        let msg2 = resp.write_message(b"ok").unwrap();
        let ack = init.read_message(&msg2).unwrap();
        assert_eq!(ack, b"ok");

        let mut recv_seed_arr = [0u8; 32];
        recv_seed_arr.copy_from_slice(&recv_seed);
        let c1 = init.into_completed(&seed, Some(mac_id.public_key())).unwrap();
        let c2 = resp
            .into_completed(&recv_seed_arr, Some(android_id.public_key()))
            .unwrap();
        assert_eq!(c1.media_keys.session_tag, c2.media_keys.session_tag);

        // Simulate macOS rotating its static key so Android's cached IK hello cannot be opened:
        let rotated_mac_id = StaticIdentity::generate().unwrap();
        let mut stale_ik_init =
            NoiseControlHandshake::new_ik_initiator(&android_id, mac_id.public_key()).unwrap();
        let stale_hello = stale_ik_init.write_message(&seed).unwrap();
        let mut rotated_resp = NoiseControlHandshake::new_ik_responder(&rotated_mac_id).unwrap();
        assert_eq!(
            rotated_resp.read_ik_initial_or_signal_fallback(&stale_hello),
            Err(CryptoError::IkFallbackRequired)
        );

        // Both sides cleanly transition to XX fallback:
        let mut xx_init = NoiseControlHandshake::new_xx_fallback_initiator(&android_id).unwrap();
        let mut xx_resp =
            NoiseControlHandshake::new_xx_fallback_responder(&rotated_mac_id).unwrap();
        let x1 = xx_init.write_message(b"").unwrap();
        xx_resp.read_message(&x1).unwrap();
        let x2 = xx_resp.write_message(b"").unwrap();
        xx_init.read_message(&x2).unwrap();
        let x3 = xx_init.write_message(&seed).unwrap();
        let r_seed = xx_resp.read_message(&x3).unwrap();
        assert_eq!(r_seed.as_slice(), &seed);
    }

    #[test]
    fn stateless_aead_survives_packet_loss_reordering_forgery_and_u32_rollover() {
        for suite in [
            MediaCipherSuite::Aes256Gcm,
            MediaCipherSuite::ChaCha20Poly1305,
        ] {
            let key = [0x42u8; 32];
            let mut sealer =
                StatelessMediaSealer::new(suite, &key, 1, MediaDirection::AndroidToMac);
            let mut opener =
                StatelessMediaOpener::new(suite, &key, 1, MediaDirection::AndroidToMac);

            // Start 3 packets before u32::MAX to test packet_seq rollover (ROC 0 -> 1) AND drops!
            sealer.set_next_extended_seq(0, (u32::MAX as u64) - 2);

            let mut packets = Vec::new();
            for i in 0..8u8 {
                let (roc, seq) = sealer.next_seq(0);
                let aad = [i; 24];
                let mut payload = vec![i ^ 0xAA; 120];
                let tag = sealer.seal_in_place(0, roc, seq, &aad, &mut payload).unwrap();
                packets.push((seq, aad, payload, tag, i));
            }

            // Drop packet 1 and packet 4 completely, and reorder remaining packets!
            let delivery_order = [0usize, 3, 2, 6, 5, 7];
            for idx in delivery_order {
                let (seq, aad, ref ciphertext, ref tag, orig_marker) = packets[idx];

                // Forged packet with seq + 500 MUST fail auth AND must NOT advance replay window!
                let mut forged_ct = ciphertext.clone();
                forged_ct[0] ^= 0xFF;
                assert_eq!(
                    opener.open_in_place(0, seq.wrapping_add(500), &aad, &mut forged_ct, tag),
                    Err(CryptoError::AeadAuthenticationFailed)
                );

                // Tampered AAD header MUST also fail authentication!
                let mut bad_aad = aad;
                bad_aad[16] ^= 0x01;
                let mut ct_copy = ciphertext.clone();
                assert_eq!(
                    opener.open_in_place(0, seq, &bad_aad, &mut ct_copy, tag),
                    Err(CryptoError::AeadAuthenticationFailed)
                );

                // Genuine packet opens cleanly despite out-of-order arrival and u32 rollover!
                let mut valid_ct = ciphertext.clone();
                opener
                    .open_in_place(0, seq, &aad, &mut valid_ct, tag)
                    .expect("valid out-of-order / rolled-over packet must decrypt");
                assert!(valid_ct.iter().all(|&b| b == (orig_marker ^ 0xAA)));

                // Replaying the exact same packet is rejected immediately!
                let mut replay_ct = ciphertext.clone();
                assert_eq!(
                    opener.open_in_place(0, seq, &aad, &mut replay_ct, tag),
                    Err(CryptoError::ReplayDetected)
                );
            }
        }
    }

    #[test]
    fn replay_window_accepts_late_retransmit_across_whole_keyframe_and_rejects_beyond_window() {
        let mut w = ReplayWindow::new();
        // Packets 0..=200 arrive except 2 and 3 (lost in the first FEC block of an IDR).
        for seq in 0..=200u64 {
            if seq == 2 || seq == 3 {
                continue;
            }
            w.check(seq).unwrap();
            w.commit(seq);
        }
        // Micro-NACK retransmits arrive ~198 packets later: must be accepted, then marked seen.
        for seq in [2u64, 3] {
            assert_eq!(w.check(seq), Ok(()));
            w.commit(seq);
            assert_eq!(w.check(seq), Err(CryptoError::ReplayDetected));
        }
        // Every received packet stays marked after shifts across 64-bit word boundaries.
        for seq in [0u64, 1, 63, 64, 65, 127, 128, 199, 200] {
            assert_eq!(w.check(seq), Err(CryptoError::ReplayDetected), "seq {seq}");
        }

        // Jump far ahead: the window floor is exactly REPLAY_WINDOW_PACKETS behind the head.
        let head = 5_000u64;
        w.commit(head);
        assert_eq!(w.check(head - (REPLAY_WINDOW_PACKETS - 1)), Ok(()));
        assert_eq!(w.check(head - REPLAY_WINDOW_PACKETS), Err(CryptoError::PacketTooOld));
        assert_eq!(w.check(head), Err(CryptoError::ReplayDetected));
        // Old bits were cleared by the large jump, not carried over.
        assert_eq!(w.check(4_500), Ok(()));
    }

    #[test]
    fn sealer_keeps_independent_sequence_spaces_per_stream() {
        let key = [0x11u8; 32];
        let mut sealer = StatelessMediaSealer::new(
            MediaCipherSuite::Aes256Gcm,
            &key,
            1,
            MediaDirection::AndroidToMac,
        );
        assert_eq!(sealer.next_seq(0), (0, 0));
        assert_eq!(sealer.next_seq(1), (0, 0));
        assert_eq!(sealer.next_seq(1), (0, 1));
        assert_eq!(sealer.next_seq(0), (0, 1));
    }
}
