//! Tier-1 Pure-Rust ADB smart-server (`127.0.0.1:5037`) stream client and direct USB ADB
//! 24-byte protocol packet codec (zero dependency on an external `adb` CLI binary).

use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::time::Duration;

use crate::TransportError;

/// Default local ADB daemon multiplexer endpoint on macOS.
pub const ADB_SERVER_ADDR: &str = "127.0.0.1:5037";

/// Default TCP port opened inside the Android LensBridge service for ADB direct streaming.
pub const DEFAULT_LENSBRIDGE_USB_PORT: u16 = 55501;

/// ADB USB wire command constants (little-endian 4-byte ASCII tags).
pub const ADB_CMD_CNXN: u32 = 0x4E58_4E43; // "CNXN"
pub const ADB_CMD_AUTH: u32 = 0x4854_5541; // "AUTH"
pub const ADB_CMD_OPEN: u32 = 0x4E45_504F; // "OPEN"
pub const ADB_CMD_OKAY: u32 = 0x5941_4B4F; // "OKAY"
pub const ADB_CMD_WRTE: u32 = 0x4554_5257; // "WRTE"
pub const ADB_CMD_CLSE: u32 = 0x4553_4C43; // "CLSE"

/// Connected Android device entry reported by `host:devices-l`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AdbDeviceEntry {
    pub serial: String,
    pub state: String,
    pub model: Option<String>,
}

/// Formats an ADB smart-socket request with its 4-character uppercase/lowercase ASCII hex length prefix.
pub fn format_adb_smart_request(command: &str) -> Vec<u8> {
    format!("{:04x}{command}", command.len()).into_bytes()
}

/// Parses `host:devices-l` text payload into structured [`AdbDeviceEntry`] records.
pub fn parse_adb_devices_list(body: &str) -> Vec<AdbDeviceEntry> {
    let mut out = Vec::new();
    for line in body.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let mut parts = trimmed.split_whitespace();
        let Some(serial) = parts.next() else {
            continue;
        };
        let Some(state) = parts.next() else {
            continue;
        };
        let mut model = None;
        for token in parts {
            if let Some(m) = token.strip_prefix("model:") {
                model = Some(m.replace('_', " "));
            }
        }
        out.push(AdbDeviceEntry {
            serial: serial.to_string(),
            state: state.to_string(),
            model,
        });
    }
    out
}

/// Pure-Rust ADB smart-server client speaking directly to `127.0.0.1:5037` without spawning
/// `adb forward` or fighting Android Studio's ADB daemon.
pub struct PureRustAdbClient {
    server_addr: SocketAddr,
}

impl Default for PureRustAdbClient {
    fn default() -> Self {
        Self::new(ADB_SERVER_ADDR.parse().expect("valid static socket addr"))
    }
}

impl PureRustAdbClient {
    /// Creates an ADB smart-socket client targeting `server_addr`.
    pub const fn new(server_addr: SocketAddr) -> Self {
        Self { server_addr }
    }

    /// Queries currently attached USB/wireless ADB devices via `host:devices-l`.
    pub fn list_devices(&self, timeout: Duration) -> Result<Vec<AdbDeviceEntry>, TransportError> {
        let mut stream = TcpStream::connect_timeout(&self.server_addr, timeout)?;
        stream.set_read_timeout(Some(timeout))?;
        stream.set_write_timeout(Some(timeout))?;

        send_adb_command(&mut stream, "host:devices-l")?;
        let mut len_hex = [0u8; 4];
        stream.read_exact(&mut len_hex)?;
        let len_str = std::str::from_utf8(&len_hex)
            .map_err(|_| TransportError::UsbProtocol("invalid ADB hex length".into()))?;
        let body_len = usize::from_str_radix(len_str, 16)
            .map_err(|_| TransportError::UsbProtocol("malformed ADB hex length".into()))?;

        let mut body = vec![0u8; body_len];
        stream.read_exact(&mut body)?;
        let text = String::from_utf8_lossy(&body);
        Ok(parse_adb_devices_list(&text))
    }

    /// Opens a direct zero-port-forward TCP tunnel into `tcp:<device_port>` on Android `serial`
    /// by Upgrading the smart socket (`host:transport:<serial>` -> `tcp:<device_port>`).
    pub fn open_device_tcp_stream(
        &self,
        serial: &str,
        device_port: u16,
        timeout: Duration,
    ) -> Result<TcpStream, TransportError> {
        let mut stream = TcpStream::connect_timeout(&self.server_addr, timeout)?;
        stream.set_nodelay(true)?;
        stream.set_read_timeout(Some(timeout))?;
        stream.set_write_timeout(Some(timeout))?;

        send_adb_command(&mut stream, &format!("host:transport:{serial}"))?;
        send_adb_command(&mut stream, &format!("tcp:{device_port}"))?;

        stream.set_read_timeout(None)?;
        stream.set_write_timeout(None)?;
        Ok(stream)
    }

    /// `adb -s <serial> reverse tcp:<device_port> tcp:<host_port>`: connections the phone makes
    /// to `127.0.0.1:<device_port>` reach `<host_port>` on this Mac over the USB cable.
    /// Replaces an existing reverse for the same device port.
    pub fn reverse_forward(
        &self,
        serial: &str,
        device_port: u16,
        host_port: u16,
        timeout: Duration,
    ) -> Result<(), TransportError> {
        let mut stream = TcpStream::connect_timeout(&self.server_addr, timeout)?;
        stream.set_read_timeout(Some(timeout))?;
        stream.set_write_timeout(Some(timeout))?;

        send_adb_command(&mut stream, &format!("host:transport:{serial}"))?;
        // The first OKAY says the device accepted the service; the second is its result.
        send_adb_command(
            &mut stream,
            &format!("reverse:forward:tcp:{device_port};tcp:{host_port}"),
        )?;
        read_adb_status(&mut stream)
    }
}

fn send_adb_command(stream: &mut TcpStream, cmd: &str) -> Result<(), TransportError> {
    let req = format_adb_smart_request(cmd);
    stream.write_all(&req)?;
    read_adb_status(stream)
}

/// Reads an `OKAY` or `FAIL<hex len><reason>` status from the ADB server.
fn read_adb_status(stream: &mut TcpStream) -> Result<(), TransportError> {
    let mut status = [0u8; 4];
    stream.read_exact(&mut status)?;
    if &status == b"OKAY" {
        return Ok(());
    }
    if &status == b"FAIL" {
        let mut len_hex = [0u8; 4];
        if stream.read_exact(&mut len_hex).is_ok() {
            if let Ok(hex_str) = std::str::from_utf8(&len_hex) {
                if let Ok(len) = usize::from_str_radix(hex_str, 16) {
                    let mut reason = vec![0u8; len.min(512)];
                    let _ = stream.read_exact(&mut reason);
                    return Err(TransportError::UsbProtocol(format!(
                        "ADB FAIL: {}",
                        String::from_utf8_lossy(&reason)
                    )));
                }
            }
        }
    }
    Err(TransportError::UsbProtocol("unexpected ADB status header".into()))
}

/// 24-byte direct USB ADB transport packet header used when speaking raw USB bulk transfers
/// directly via `nusb` without any local `adbd` host server running.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DirectUsbAdbHeader {
    pub command: u32,
    pub arg0: u32,
    pub arg1: u32,
    pub data_length: u32,
    pub data_crc32_sum: u32,
    pub magic: u32,
}

impl DirectUsbAdbHeader {
    /// Builds a valid 24-byte ADB USB packet header with additive payload checksum and `command ^ 0xFFFF_FFFF` magic.
    pub fn build(command: u32, arg0: u32, arg1: u32, payload: &[u8]) -> Self {
        let sum: u32 = payload
            .iter()
            .fold(0u32, |acc, &b| acc.wrapping_add(b as u32));
        Self {
            command,
            arg0,
            arg1,
            data_length: payload.len() as u32,
            data_crc32_sum: sum,
            magic: command ^ 0xFFFF_FFFF,
        }
    }

    /// Serializes this ADB USB header to 24 little-endian bytes.
    pub fn encode(&self) -> [u8; 24] {
        let mut out = [0u8; 24];
        out[0..4].copy_from_slice(&self.command.to_le_bytes());
        out[4..8].copy_from_slice(&self.arg0.to_le_bytes());
        out[8..12].copy_from_slice(&self.arg1.to_le_bytes());
        out[12..16].copy_from_slice(&self.data_length.to_le_bytes());
        out[16..20].copy_from_slice(&self.data_crc32_sum.to_le_bytes());
        out[20..24].copy_from_slice(&self.magic.to_le_bytes());
        out
    }

    /// Parses and validates a 24-byte little-endian ADB USB header.
    pub fn decode(bytes: &[u8; 24]) -> Result<Self, TransportError> {
        let command = u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]);
        let arg0 = u32::from_le_bytes([bytes[4], bytes[5], bytes[6], bytes[7]]);
        let arg1 = u32::from_le_bytes([bytes[8], bytes[9], bytes[10], bytes[11]]);
        let data_length = u32::from_le_bytes([bytes[12], bytes[13], bytes[14], bytes[15]]);
        let data_crc32_sum = u32::from_le_bytes([bytes[16], bytes[17], bytes[18], bytes[19]]);
        let magic = u32::from_le_bytes([bytes[20], bytes[21], bytes[22], bytes[23]]);
        if magic != (command ^ 0xFFFF_FFFF) {
            return Err(TransportError::UsbProtocol("ADB USB header magic mismatch".into()));
        }
        Ok(Self {
            command,
            arg0,
            arg1,
            data_length,
            data_crc32_sum,
            magic,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;
    use std::thread;

    /// Serves one client: reads each length-prefixed request, records it, and answers with
    /// the next scripted reply.
    fn fake_adb_server(replies: Vec<&'static [u8]>) -> (SocketAddr, thread::JoinHandle<Vec<String>>) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let handle = thread::spawn(move || {
            let (mut conn, _) = listener.accept().unwrap();
            let mut requests = Vec::new();
            let mut replies = replies.into_iter();
            loop {
                let mut len_hex = [0u8; 4];
                if conn.read_exact(&mut len_hex).is_err() {
                    break;
                }
                let len = usize::from_str_radix(std::str::from_utf8(&len_hex).unwrap(), 16).unwrap();
                let mut body = vec![0u8; len];
                conn.read_exact(&mut body).unwrap();
                requests.push(String::from_utf8(body).unwrap());
                let Some(reply) = replies.next() else { break };
                conn.write_all(reply).unwrap();
            }
            requests
        });
        (addr, handle)
    }

    #[test]
    fn reverse_forward_selects_the_device_then_installs_the_reverse() {
        let (addr, server) = fake_adb_server(vec![b"OKAY", b"OKAYOKAY"]);
        PureRustAdbClient::new(addr)
            .reverse_forward("R5CX1234", 55501, 55501, Duration::from_secs(1))
            .expect("reverse installed");
        assert_eq!(
            server.join().unwrap(),
            vec!["host:transport:R5CX1234", "reverse:forward:tcp:55501;tcp:55501"],
        );
    }

    #[test]
    fn reverse_forward_reports_the_devices_failure_reason() {
        let (addr, server) = fake_adb_server(vec![b"OKAY", b"OKAYFAIL0011cannot bind 55501"]);
        let err = PureRustAdbClient::new(addr)
            .reverse_forward("R5CX1234", 55501, 55501, Duration::from_secs(1))
            .expect_err("device refused");
        assert!(err.to_string().contains("cannot bind 55501"), "{err}");
        server.join().unwrap();

        let (addr, server) = fake_adb_server(vec![b"FAIL000edevice offline"]);
        let err = PureRustAdbClient::new(addr)
            .reverse_forward("R5CX1234", 55501, 55501, Duration::from_secs(1))
            .expect_err("unknown device");
        assert!(err.to_string().contains("device offline"), "{err}");
        server.join().unwrap();
    }
}
