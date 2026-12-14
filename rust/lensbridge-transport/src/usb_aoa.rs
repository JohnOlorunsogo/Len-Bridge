//! Tier-2 User-Space Android Open Accessory (AOA 2.0) host negotiation (`51`/`52`/`53`),
//! Samsung/Redmi/Pixel OEM USB Vendor ID matching, and bulk stream multiplexer framing.

use serde::{Deserialize, Serialize};

use crate::TransportError;

/// Google USB Vendor ID (`0x18D1`), also adopted by all Android devices once switched into AOA mode.
pub const GOOGLE_USB_VID: u16 = 0x18D1;

/// Standard AOA 2.0 Product IDs (`0x2D00` = accessory, `0x2D01` = accessory + ADB).
pub const AOA_PID_ACCESSORY: u16 = 0x2D00;
pub const AOA_PID_ACCESSORY_ADB: u16 = 0x2D01;

/// AOA vendor control request codes (`USB_TYPE_VENDOR`).
pub const AOA_REQ_GET_PROTOCOL: u8 = 51;
pub const AOA_REQ_SEND_STRING: u8 = 52;
pub const AOA_REQ_START_ACCESSORY: u8 = 53;

/// AOA string descriptor indices matching `res/xml/accessory_filter.xml` on Android.
pub const AOA_STR_MANUFACTURER: u16 = 0;
pub const AOA_STR_MODEL: u16 = 1;
pub const AOA_STR_DESCRIPTION: u16 = 2;
pub const AOA_STR_VERSION: u16 = 3;
pub const AOA_STR_URI: u16 = 4;
pub const AOA_STR_SERIAL: u16 = 5;

/// Canonical LensBridge AOA identity strings (must match `accessory_filter.xml` in `android_app`).
pub const LENSBRIDGE_AOA_MANUFACTURER: &str = "Tekskillz";
pub const LENSBRIDGE_AOA_MODEL: &str = "LensBridge Continuity Host";
pub const LENSBRIDGE_AOA_DESCRIPTION: &str = "LensBridge macOS Continuity Camera Bridge";
pub const LENSBRIDGE_AOA_VERSION: &str = "1.0";
pub const LENSBRIDGE_AOA_URI: &str = "https://tekskillz.com/lensbridge";

/// Well-known Android OEM USB Vendor IDs prioritized for automatic detection (Samsung & Xiaomi/Redmi first).
pub const KNOWN_ANDROID_USB_VIDS: &[(u16, &str)] = &[
    (0x04E8, "Samsung"),
    (0x2717, "Xiaomi / Redmi"),
    (0x18D1, "Google"),
    (0x22D9, "OPPO / OnePlus / Realme"),
    (0x22B8, "Motorola"),
    (0x054C, "Sony"),
    (0x0B05, "ASUS"),
    (0x2A70, "Nothing / OnePlus"),
    (0x1004, "LG"),
    (0x0FCE, "Sony Ericsson"),
    (0x2916, "Fairphone"),
];

/// Returns the human-readable Android OEM name if `vendor_id` is a recognized Android vendor.
pub fn identify_android_usb_oem(vendor_id: u16) -> Option<&'static str> {
    KNOWN_ANDROID_USB_VIDS
        .iter()
        .find(|&&(vid, _)| vid == vendor_id)
        .map(|&(_, name)| name)
}

/// Returns `true` when `(vendor_id, product_id)` is already enumerated in AOA 2.0 accessory mode.
#[inline]
pub const fn is_in_aoa_accessory_mode(vendor_id: u16, product_id: u16) -> bool {
    vendor_id == GOOGLE_USB_VID
        && (product_id == AOA_PID_ACCESSORY || product_id == AOA_PID_ACCESSORY_ADB)
}

/// Summary of an attached Android USB device discovered via `nusb` on macOS.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AttachedUsbAndroidDevice {
    pub vendor_id: u16,
    pub product_id: u16,
    pub oem_name: String,
    pub product_string: Option<String>,
    pub serial_number: Option<String>,
    pub already_in_aoa_mode: bool,
}

/// Channel tag multiplexed over a single AOA 2.0 bulk pipe (`16 KiB` blocking bulk transfers).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum UsbMuxChannel {
    /// Reliable Protobuf control frame.
    Control = 0x01,
    /// Low-latency 24B-AAD encrypted media packet.
    Media = 0x02,
}

/// Encodes a multiplexed frame `[channel: u8, len: u24 BE][payload]` for USB AOA bulk transfer.
pub fn encode_usb_mux_frame(
    channel: UsbMuxChannel,
    payload: &[u8],
) -> Result<Vec<u8>, TransportError> {
    if payload.is_empty() || payload.len() > 0x00FF_FFFF {
        return Err(TransportError::UsbProtocol(
            "invalid USB mux frame payload length".into(),
        ));
    }
    let len = payload.len() as u32;
    let mut out = Vec::with_capacity(4 + payload.len());
    out.push(channel as u8);
    out.push(((len >> 16) & 0xFF) as u8);
    out.push(((len >> 8) & 0xFF) as u8);
    out.push((len & 0xFF) as u8);
    out.extend_from_slice(payload);
    Ok(out)
}

/// Decodes one `[channel: u8, len: u24 BE][payload]` frame from `buf`, returning `(channel, payload, consumed_bytes)`.
pub fn try_decode_usb_mux_frame(
    buf: &[u8],
) -> Result<Option<(UsbMuxChannel, &[u8], usize)>, TransportError> {
    if buf.len() < 4 {
        return Ok(None);
    }
    let channel = match buf[0] {
        0x01 => UsbMuxChannel::Control,
        0x02 => UsbMuxChannel::Media,
        other => {
            return Err(TransportError::UsbProtocol(format!(
                "unknown USB mux channel 0x{other:02x}"
            )));
        }
    };
    let len = ((buf[1] as usize) << 16) | ((buf[2] as usize) << 8) | (buf[3] as usize);
    if len == 0 || len > 256 * 1024 {
        return Err(TransportError::UsbProtocol(format!(
            "out-of-bounds USB mux payload length {len}"
        )));
    }
    if buf.len() < 4 + len {
        return Ok(None);
    }
    Ok(Some((channel, &buf[4..4 + len], 4 + len)))
}

/// Enumerates currently connected Android USB devices on macOS using pure-Rust IOKit (`nusb`).
#[cfg(target_os = "macos")]
pub fn enumerate_macos_android_usb_devices() -> Result<Vec<AttachedUsbAndroidDevice>, TransportError> {
    let devices = nusb::list_devices()
        .map_err(|e| TransportError::UsbProtocol(format!("nusb list_devices failed: {e}")))?;

    let mut found = Vec::new();
    for info in devices {
        let vid = info.vendor_id();
        let pid = info.product_id();
        let in_aoa = is_in_aoa_accessory_mode(vid, pid);
        if let Some(oem) = identify_android_usb_oem(vid) {
            found.push(AttachedUsbAndroidDevice {
                vendor_id: vid,
                product_id: pid,
                oem_name: oem.to_string(),
                product_string: info.product_string().map(ToOwned::to_owned),
                serial_number: info.serial_number().map(ToOwned::to_owned),
                already_in_aoa_mode: in_aoa,
            });
        }
    }
    Ok(found)
}

/// Sends AOA 2.0 vendor control transfers (`51` -> `52` x 6 -> `53`) on macOS to switch an
/// attached Samsung, Redmi, or Pixel phone into zero-ADB Accessory Mode.
#[cfg(target_os = "macos")]
pub fn switch_macos_device_to_aoa(
    vendor_id: u16,
    product_id: u16,
    host_serial: &str,
) -> Result<u16, TransportError> {
    use std::time::Duration;
    use nusb::transfer::{Control, ControlType, Recipient};

    let dev_info = nusb::list_devices()
        .map_err(|e| TransportError::UsbProtocol(e.to_string()))?
        .find(|d| d.vendor_id() == vendor_id && d.product_id() == product_id)
        .ok_or_else(|| TransportError::UsbProtocol("target USB device not found".into()))?;

    let dev = dev_info
        .open()
        .map_err(|e| TransportError::UsbProtocol(format!("USB open failed: {e}")))?;

    let mut proto_buf = [0u8; 2];
    let n = dev
        .control_in_blocking(
            Control {
                control_type: ControlType::Vendor,
                recipient: Recipient::Device,
                request: AOA_REQ_GET_PROTOCOL,
                value: 0,
                index: 0,
            },
            &mut proto_buf,
            Duration::from_secs(1),
        )
        .map_err(|e| TransportError::UsbProtocol(format!("AOA control_in failed: {e}")))?;
    if n < 2 {
        return Err(TransportError::UsbProtocol("short AOA protocol reply".into()));
    }
    let aoa_version = u16::from_le_bytes(proto_buf);
    if aoa_version == 0 {
        return Err(TransportError::UsbProtocol(
            "device reported AOA protocol 0 (unsupported)".into(),
        ));
    }

    let strings = [
        (AOA_STR_MANUFACTURER, LENSBRIDGE_AOA_MANUFACTURER),
        (AOA_STR_MODEL, LENSBRIDGE_AOA_MODEL),
        (AOA_STR_DESCRIPTION, LENSBRIDGE_AOA_DESCRIPTION),
        (AOA_STR_VERSION, LENSBRIDGE_AOA_VERSION),
        (AOA_STR_URI, LENSBRIDGE_AOA_URI),
        (AOA_STR_SERIAL, host_serial),
    ];

    for (idx, val) in strings {
        let mut nul_terminated = Vec::with_capacity(val.len() + 1);
        nul_terminated.extend_from_slice(val.as_bytes());
        nul_terminated.push(0);
        dev.control_out_blocking(
            Control {
                control_type: ControlType::Vendor,
                recipient: Recipient::Device,
                request: AOA_REQ_SEND_STRING,
                value: 0,
                index: idx,
            },
            &nul_terminated,
            Duration::from_secs(1),
        )
        .map_err(|e| TransportError::UsbProtocol(format!("AOA control_out failed: {e}")))?;
    }

    dev.control_out_blocking(
        Control {
            control_type: ControlType::Vendor,
            recipient: Recipient::Device,
            request: AOA_REQ_START_ACCESSORY,
            value: 0,
            index: 0,
        },
        &[],
        Duration::from_secs(1),
    )
    .map_err(|e| TransportError::UsbProtocol(format!("AOA start failed: {e}")))?;

    Ok(aoa_version)
}
