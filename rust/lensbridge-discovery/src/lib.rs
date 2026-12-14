//! Hybrid USB (`nusb`), BLE GATT proximity IP bootstrap, and Bonjour/mDNS (`_lensbridge._udp.local.`)
//! endpoint discovery and automatic transport ranking.

use std::collections::HashMap;
use std::net::IpAddr;

use lensbridge_proto::TransportKind;
use mdns_sd::{ServiceDaemon, ServiceInfo};
use serde::{Deserialize, Serialize};
use thiserror::Error;

/// Bonjour / mDNS service type advertised by LensBridge macOS hosts and Android companions.
pub const LENSBRIDGE_MDNS_SERVICE_TYPE: &str = "_lensbridge._udp.local.";

/// Custom 128-bit BLE GATT service UUID used for proximity detection and VPN-proof IP bootstrap.
pub const LENSBRIDGE_BLE_SERVICE_UUID: &str = "7B93E100-5C4F-4E9B-8A1A-4C454E534252";

/// BLE GATT characteristic UUID carrying compact [`BleProximityEndpoint`] JSON/Base64 bootstrap info.
pub const LENSBRIDGE_BLE_ENDPOINT_CHAR_UUID: &str = "7B93E101-5C4F-4E9B-8A1A-4C454E534252";

/// Discovery and endpoint resolution errors.
#[derive(Debug, Error)]
pub enum DiscoveryError {
    #[error("mDNS daemon error: {0}")]
    Mdns(String),
    #[error("BLE proximity payload invalid: {0}")]
    InvalidBlePayload(String),
    #[error("USB enumeration error: {0}")]
    Usb(String),
}

/// Compact BLE GATT characteristic payload (`<= 180` bytes) exchanged over CoreBluetooth / Android BLE
/// so peers discover direct LAN & USB-NCM IPs even when Twingate/corporate VPNs filter multicast mDNS.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BleProximityEndpoint {
    /// Protocol version (`1`).
    pub v: u8,
    /// 8-hex-char SHA-256 fingerprint of the peer's X25519 static public key.
    pub fp: String,
    /// Human-readable device label.
    pub name: String,
    /// Reliable control TCP port.
    pub ctrl_port: u16,
    /// Stateless AEAD media UDP port.
    pub udp_port: u16,
    /// Candidate LAN / USB-NCM IPv4 addresses.
    pub ips: Vec<String>,
    /// True when the Android phone's gyro/gravity sensor detects stationary landscape lid mounting.
    pub mounted: bool,
}

impl BleProximityEndpoint {
    /// Encodes this proximity record into compact UTF-8 JSON bytes for BLE GATT reads/notifications.
    pub fn to_gatt_bytes(&self) -> Result<Vec<u8>, DiscoveryError> {
        serde_json::to_vec(self).map_err(|e| DiscoveryError::InvalidBlePayload(e.to_string()))
    }

    /// Parses a BLE GATT characteristic value back into a [`BleProximityEndpoint`].
    pub fn from_gatt_bytes(bytes: &[u8]) -> Result<Self, DiscoveryError> {
        let parsed: Self = serde_json::from_slice(bytes)
            .map_err(|e| DiscoveryError::InvalidBlePayload(e.to_string()))?;
        if parsed.v != 1 {
            return Err(DiscoveryError::InvalidBlePayload(format!(
                "unsupported BLE proximity version {}",
                parsed.v
            )));
        }
        Ok(parsed)
    }
}

/// Discovered route to a paired or pairable peer over a specific physical transport.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TransportCandidate {
    pub device_id: String,
    pub device_name: String,
    pub public_key_fingerprint: String,
    pub transport: TransportKind,
    pub host_or_serial: String,
    pub control_port: u16,
    pub media_udp_port: u16,
    pub usb_ncm_hijacks_default_route: bool,
    pub rssi_dbm: Option<i16>,
}

impl TransportCandidate {
    /// Computes deterministic priority score:
    /// `USB AOA 2.0 > USB ADB > USB NCM (non-hijacking) > 5GHz Wi-Fi > 2.4GHz Wi-Fi`.
    pub fn priority_score(&self) -> i32 {
        let base = match self.transport {
            TransportKind::UsbAoa => 1_000,
            TransportKind::UsbAdb => 950,
            TransportKind::UsbNcm => {
                if self.usb_ncm_hijacks_default_route {
                    400 // Demote below 5GHz Wi-Fi if USB tethering hijacked macOS default internet gateway!
                } else {
                    850
                }
            }
            TransportKind::Wifi5ghz => 700,
            TransportKind::Wifi24ghz => 500,
            TransportKind::Unspecified => 100,
        };
        let rssi_bonus = self.rssi_dbm.map(|r| (r + 100).clamp(-30, 40) as i32).unwrap_or(0);
        base + rssi_bonus
    }

    /// Returns `true` if this candidate is a wired USB transport.
    pub fn is_wired_usb(&self) -> bool {
        matches!(
            self.transport,
            TransportKind::UsbAoa | TransportKind::UsbAdb | TransportKind::UsbNcm
        )
    }
}

/// Ranks transport candidates highest-priority first (`primary` at index 0, wireless failover ready).
pub fn rank_transport_candidates(mut candidates: Vec<TransportCandidate>) -> Vec<TransportCandidate> {
    candidates.sort_by(|a, b| b.priority_score().cmp(&a.priority_score()));
    candidates
}

/// Selects `(best_primary, best_wireless_failover)` for a target `device_id` so mid-call USB
/// unplug can fail over to pre-warmed 5 GHz Wi-Fi in `< 1.0 s`.
pub fn select_primary_and_failover(
    candidates: &[TransportCandidate],
    device_id: &str,
) -> (Option<TransportCandidate>, Option<TransportCandidate>) {
    let mut matching: Vec<TransportCandidate> = candidates
        .iter()
        .filter(|c| c.device_id == device_id)
        .cloned()
        .collect();
    matching.sort_by(|a, b| b.priority_score().cmp(&a.priority_score()));

    let primary = matching.first().cloned();
    let wireless_backup = matching
        .into_iter()
        .find(|c| matches!(c.transport, TransportKind::Wifi5ghz | TransportKind::Wifi24ghz));
    (primary, wireless_backup)
}

/// Wrapper around `mdns-sd` advertising and browsing `_lensbridge._udp.local.` on the local LAN.
pub struct MdnsDiscoveryAgent {
    daemon: ServiceDaemon,
    registered_fullname: Option<String>,
}

impl MdnsDiscoveryAgent {
    /// Starts an mDNS service daemon.
    pub fn new() -> Result<Self, DiscoveryError> {
        let daemon =
            ServiceDaemon::new().map_err(|e| DiscoveryError::Mdns(e.to_string()))?;
        Ok(Self {
            daemon,
            registered_fullname: None,
        })
    }

    /// Advertises this host or companion on `_lensbridge._udp.local.`.
    pub fn advertise_host(
        &mut self,
        instance_id: &str,
        display_name: &str,
        pub_fingerprint: &str,
        ip: IpAddr,
        control_port: u16,
        media_udp_port: u16,
    ) -> Result<(), DiscoveryError> {
        let mut props = HashMap::new();
        props.insert("ver".to_string(), "1".to_string());
        props.insert("name".to_string(), display_name.to_string());
        props.insert("fp".to_string(), pub_fingerprint.to_string());
        props.insert("udp".to_string(), media_udp_port.to_string());

        let host_label = format!("lensbridge-{instance_id}.local.");
        let info = ServiceInfo::new(
            LENSBRIDGE_MDNS_SERVICE_TYPE,
            instance_id,
            &host_label,
            ip,
            control_port,
            Some(props),
        )
        .map_err(|e| DiscoveryError::Mdns(e.to_string()))?;

        let fullname = info.get_fullname().to_string();
        self.daemon
            .register(info)
            .map_err(|e| DiscoveryError::Mdns(e.to_string()))?;
        self.registered_fullname = Some(fullname);
        Ok(())
    }

    /// Cleanly unregisters and shuts down the mDNS service daemon.
    pub fn shutdown(mut self) {
        if let Some(fullname) = self.registered_fullname.take() {
            let _ = self.daemon.unregister(&fullname);
        }
        let _ = self.daemon.shutdown();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ble_gatt_proximity_payload_stays_within_ble_mtu_and_roundtrips() {
        let ep = BleProximityEndpoint {
            v: 1,
            fp: "a1b2c3d4".into(),
            name: "John's MacBook Pro".into(),
            ctrl_port: 55501,
            udp_port: 55502,
            ips: vec!["192.168.1.42".into(), "192.168.42.10".into()],
            mounted: true,
        };
        let bytes = ep.to_gatt_bytes().unwrap();
        assert!(bytes.len() <= 180, "BLE GATT payload was {} bytes", bytes.len());
        let decoded = BleProximityEndpoint::from_gatt_bytes(&bytes).unwrap();
        assert_eq!(decoded, ep);
    }

    #[test]
    fn transport_ranker_prioritizes_usb_aoa_adb_and_penalizes_hijacking_ncm() {
        let candidates = vec![
            TransportCandidate {
                device_id: "samsung-s24".into(),
                device_name: "Galaxy S24".into(),
                public_key_fingerprint: "11223344".into(),
                transport: TransportKind::Wifi24ghz,
                host_or_serial: "192.168.1.90".into(),
                control_port: 55501,
                media_udp_port: 55502,
                usb_ncm_hijacks_default_route: false,
                rssi_dbm: Some(-62),
            },
            TransportCandidate {
                device_id: "samsung-s24".into(),
                device_name: "Galaxy S24".into(),
                public_key_fingerprint: "11223344".into(),
                transport: TransportKind::UsbNcm,
                host_or_serial: "192.168.42.129".into(),
                control_port: 55501,
                media_udp_port: 55502,
                usb_ncm_hijacks_default_route: true, // Hijacking route -> demoted below 5GHz Wi-Fi!
                rssi_dbm: None,
            },
            TransportCandidate {
                device_id: "samsung-s24".into(),
                device_name: "Galaxy S24".into(),
                public_key_fingerprint: "11223344".into(),
                transport: TransportKind::Wifi5ghz,
                host_or_serial: "192.168.1.90".into(),
                control_port: 55501,
                media_udp_port: 55502,
                usb_ncm_hijacks_default_route: false,
                rssi_dbm: Some(-48),
            },
            TransportCandidate {
                device_id: "samsung-s24".into(),
                device_name: "Galaxy S24".into(),
                public_key_fingerprint: "11223344".into(),
                transport: TransportKind::UsbAoa,
                host_or_serial: "usb:04e8:6860".into(),
                control_port: 0,
                media_udp_port: 0,
                usb_ncm_hijacks_default_route: false,
                rssi_dbm: None,
            },
        ];

        let ranked = rank_transport_candidates(candidates.clone());
        assert_eq!(ranked[0].transport, TransportKind::UsbAoa);
        assert_eq!(ranked[1].transport, TransportKind::Wifi5ghz);
        assert_eq!(ranked[3].transport, TransportKind::UsbNcm);

        let (primary, backup) = select_primary_and_failover(&candidates, "samsung-s24");
        assert_eq!(primary.unwrap().transport, TransportKind::UsbAoa);
        assert_eq!(backup.unwrap().transport, TransportKind::Wifi5ghz);
    }
}
