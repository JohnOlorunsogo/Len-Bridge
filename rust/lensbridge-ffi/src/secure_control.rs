//! Encrypted control-plane framing used after the Noise handshake completes.
//!
//! Handshake messages (`PairInit` / `PairConfirm`) travel as plain length-prefixed protobuf
//! because they carry the Noise handshake itself. Every envelope after that is a 4-byte
//! big-endian length followed by a Noise transport ciphertext of the protobuf envelope, so
//! camera commands, telemetry and Micro-NACKs are confidential and tamper-evident.

use std::io::Read;
use std::net::TcpStream;

use bytes::{Buf, BytesMut};
use lensbridge_crypto::ControlCipher;
use lensbridge_proto::ControlEnvelope;
use prost::Message;

/// Largest ciphertext frame (one Noise transport message).
const MAX_SEALED_FRAME: usize = 65_535;

/// Seals `env` into a length-prefixed ciphertext frame.
pub(crate) fn seal_envelope(cipher: &ControlCipher, env: &ControlEnvelope) -> Result<Vec<u8>, String> {
    let ct = cipher.seal(&env.encode_to_vec()).map_err(|e| e.to_string())?;
    let mut out = Vec::with_capacity(4 + ct.len());
    out.extend_from_slice(&(ct.len() as u32).to_be_bytes());
    out.extend_from_slice(&ct);
    Ok(out)
}

/// Opens the next complete frame in `buf`; `Ok(None)` when more bytes are needed. An error
/// (bad length, failed authentication, undecodable envelope) means the link must be closed.
pub(crate) fn try_open_envelope(
    cipher: &ControlCipher,
    buf: &mut BytesMut,
) -> Result<Option<ControlEnvelope>, String> {
    if buf.len() < 4 {
        return Ok(None);
    }
    let len = u32::from_be_bytes([buf[0], buf[1], buf[2], buf[3]]) as usize;
    if len == 0 || len > MAX_SEALED_FRAME {
        return Err(format!("invalid sealed control frame length {len}"));
    }
    if buf.len() < 4 + len {
        return Ok(None);
    }
    buf.advance(4);
    let ct = buf.split_to(len);
    let pt = cipher
        .open(&ct)
        .map_err(|_| "control frame failed authentication".to_string())?;
    ControlEnvelope::decode(pt.as_slice())
        .map(Some)
        .map_err(|e| format!("undecodable control envelope: {e}"))
}

/// Blocks until the next sealed envelope arrives (handshake-time reads only).
pub(crate) fn read_next_sealed_envelope(
    stream: &mut TcpStream,
    buf: &mut BytesMut,
    cipher: &ControlCipher,
) -> Result<ControlEnvelope, String> {
    let mut tmp = [0u8; 2048];
    loop {
        if let Some(env) = try_open_envelope(cipher, buf)? {
            return Ok(env);
        }
        let n = stream.read(&mut tmp).map_err(|e| e.to_string())?;
        if n == 0 {
            return Err("control stream closed during handshake".into());
        }
        buf.extend_from_slice(&tmp[..n]);
    }
}
