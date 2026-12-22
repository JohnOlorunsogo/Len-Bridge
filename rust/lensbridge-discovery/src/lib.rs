//! Hybrid USB (`nusb`), BLE GATT proximity IP bootstrap, and Bonjour/mDNS (`_lensbridge._udp.local.`)
//! endpoint discovery and automatic transport ranking.

use std::collections::{BTreeMap, HashMap};
use std::net::Ipv4Addr;
use std::time::{Duration, Instant};

use lensbridge_proto::TransportKind;
use mdns_sd::{ServiceDaemon, ServiceEvent, ServiceInfo};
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

/// A LensBridge host resolved on the LAN by [`MdnsDiscoveryAgent::browse`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MdnsHostRecord {
    /// mDNS instance name (the host's key fingerprint).
    pub instance: String,
    pub display_name: String,
    /// Fingerprint of the host's static key, as advertised in the `fp` TXT record.
    pub fingerprint: String,
    /// Routable IPv4 addresses, sorted; never loopback or link-local.
    pub ipv4: Vec<Ipv4Addr>,
    pub control_port: u16,
    pub media_udp_port: u16,
}

impl MdnsHostRecord {
    /// Builds a record from a resolved service, or `None` when it is not a usable LensBridge host.
    pub fn from_service_info(info: &ServiceInfo) -> Option<Self> {
        if info.get_property_val_str("ver") != Some("1") {
            return None;
        }
        let fingerprint = info.get_property_val_str("fp")?.to_string();
        let media_udp_port = info.get_property_val_str("udp")?.parse().ok()?;
        let mut ipv4: Vec<Ipv4Addr> = info
            .get_addresses_v4()
            .into_iter()
            .copied()
            .filter(|ip| !ip.is_loopback() && !ip.is_link_local() && !ip.is_unspecified())
            .collect();
        ipv4.sort();
        if ipv4.is_empty() {
            return None;
        }
        let fullname = info.get_fullname();
        let instance = fullname
            .strip_suffix(LENSBRIDGE_MDNS_SERVICE_TYPE)
            .map(|n| n.trim_end_matches('.'))
            .unwrap_or(fullname)
            .to_string();
        Some(Self {
            instance,
            display_name: info.get_property_val_str("name").unwrap_or_default().to_string(),
            fingerprint,
            ipv4,
            control_port: info.get_port(),
            media_udp_port,
        })
    }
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

    /// Advertises this host on `_lensbridge._udp.local.` with every non-loopback interface
    /// address, kept current by the daemon as interfaces come and go.
    pub fn advertise_host(
        &mut self,
        instance_id: &str,
        display_name: &str,
        pub_fingerprint: &str,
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
            (),
            control_port,
            Some(props),
        )
        .map_err(|e| DiscoveryError::Mdns(e.to_string()))?
        .enable_addr_auto();

        let fullname = info.get_fullname().to_string();
        self.daemon
            .register(info)
            .map_err(|e| DiscoveryError::Mdns(e.to_string()))?;
        self.registered_fullname = Some(fullname);
        Ok(())
    }

    /// Collects the LensBridge hosts that resolve within `timeout`, one record per instance.
    pub fn browse(&self, timeout: Duration) -> Result<Vec<MdnsHostRecord>, DiscoveryError> {
        let events = self
            .daemon
            .browse(LENSBRIDGE_MDNS_SERVICE_TYPE)
            .map_err(|e| DiscoveryError::Mdns(e.to_string()))?;
        let deadline = Instant::now() + timeout;
        let mut found: BTreeMap<String, MdnsHostRecord> = BTreeMap::new();
        while let Some(left) = deadline.checked_duration_since(Instant::now()) {
            match events.recv_timeout(left) {
                Ok(ServiceEvent::ServiceResolved(info)) => {
                    if let Some(rec) = MdnsHostRecord::from_service_info(&info) {
                        found.insert(rec.instance.clone(), rec);
                    }
                }
                Ok(_) => {}
                Err(_) => break,
            }
        }
        let _ = self.daemon.stop_browse(LENSBRIDGE_MDNS_SERVICE_TYPE);
        Ok(found.into_values().collect())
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

    fn service(addrs: &[std::net::IpAddr], props: &[(&str, &str)]) -> ServiceInfo {
        let props: HashMap<String, String> =
            props.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect();
        ServiceInfo::new(
            LENSBRIDGE_MDNS_SERVICE_TYPE,
            "a1b2c3d4",
            "lensbridge-a1b2c3d4.local.",
            addrs,
            55501,
            Some(props),
        )
        .unwrap()
    }

    const HOST_PROPS: &[(&str, &str)] =
        &[("ver", "1"), ("name", "Studio Mac"), ("fp", "a1b2c3d4"), ("udp", "55502")];

    #[test]
    fn mdns_record_keeps_only_routable_ipv4_addresses() {
        let addrs: Vec<std::net::IpAddr> = vec![
            "192.168.1.42".parse().unwrap(),
            "127.0.0.1".parse().unwrap(),
            "169.254.10.3".parse().unwrap(),
            "10.0.0.7".parse().unwrap(),
        ];
        let rec = MdnsHostRecord::from_service_info(&service(&addrs, HOST_PROPS)).unwrap();
        assert_eq!(
            rec,
            MdnsHostRecord {
                instance: "a1b2c3d4".into(),
                display_name: "Studio Mac".into(),
                fingerprint: "a1b2c3d4".into(),
                ipv4: vec!["10.0.0.7".parse().unwrap(), "192.168.1.42".parse().unwrap()],
                control_port: 55501,
                media_udp_port: 55502,
            }
        );
    }

    #[test]
    fn mdns_record_rejects_loopback_only_and_foreign_services() {
        let loopback: Vec<std::net::IpAddr> = vec!["127.0.0.1".parse().unwrap()];
        // What the host used to advertise: useless to a phone on the LAN.
        assert!(MdnsHostRecord::from_service_info(&service(&loopback, HOST_PROPS)).is_none());

        let lan: Vec<std::net::IpAddr> = vec!["192.168.1.42".parse().unwrap()];
        assert!(MdnsHostRecord::from_service_info(&service(&lan, &[("ver", "1")])).is_none());
        assert!(
            MdnsHostRecord::from_service_info(&service(
                &lan,
                &[("ver", "9"), ("fp", "x"), ("udp", "1")]
            ))
            .is_none()
        );
    }

    /// Needs a multicast-capable network interface, so it is not part of the default run:
    /// `cargo test -p lensbridge-discovery -- --ignored`.
    #[test]
    #[ignore]
    fn advertised_host_is_browsable_with_its_lan_address() {
        let mut host = MdnsDiscoveryAgent::new().unwrap();
        host.advertise_host("e2e0f1a2", "Browse Test Mac", "e2e0f1a2", 55701, 55702)
            .unwrap();
        let phone = MdnsDiscoveryAgent::new().unwrap();
        let found = phone.browse(Duration::from_secs(3)).unwrap();
        let rec = found
            .iter()
            .find(|r| r.fingerprint == "e2e0f1a2")
            .expect("host resolved over mDNS");
        assert_eq!((rec.control_port, rec.media_udp_port), (55701, 55702));
        assert!(!rec.ipv4.is_empty());
        assert!(rec.ipv4.iter().all(|ip| !ip.is_loopback()));
        host.shutdown();
        phone.shutdown();
    }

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
