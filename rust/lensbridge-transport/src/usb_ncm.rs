//! Tier-3 Opportunistic USB CDC-NCM / RNDIS interface detector and macOS default-route hijack guard.

use std::net::Ipv4Addr;

use serde::{Deserialize, Serialize};

/// Summary of an opportunistic USB Ethernet / CDC-NCM network link between Android and macOS.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UsbNcmCandidate {
    pub interface_name: String,
    pub local_ipv4: Ipv4Addr,
    /// `true` if macOS promoted the USB tethering link to primary default gateway, which can
    /// hijack Mac internet traffic when mobile data is off or metered.
    pub hijacks_default_route: bool,
}

/// Heuristic classifying typical Android USB Tethering / CDC-NCM IPv4 subnets
/// (Android AOSP/Samsung/Xiaomi assign `192.168.42.x`, `192.168.43.x`, `192.168.136.x`, or `172.20.10.x`
/// on point-to-point `en*` interfaces).
pub fn is_likely_android_usb_ncm_subnet(addr: Ipv4Addr) -> bool {
    let oct = addr.octets();
    (oct[0] == 192 && oct[1] == 168 && (oct[2] == 42 || oct[2] == 136 || oct[2] == 225))
        || (oct[0] == 169 && oct[1] == 254)
}

/// Evaluates `netstat -rn -f inet` style default route lines to detect whether `usb_if_name`
/// has usurped the top `default` gateway on macOS.
pub fn check_default_route_hijack(route_table_output: &str, usb_if_name: &str) -> bool {
    for line in route_table_output.lines() {
        let trimmed = line.trim();
        if !trimmed.starts_with("default ") && !trimmed.starts_with("0.0.0.0") {
            continue;
        }
        let cols: Vec<&str> = trimmed.split_whitespace().collect();
        // First default route line determines primary macOS gateway priority.
        if let Some(&iface) = cols.last() {
            return iface == usb_if_name;
        }
        if cols.len() >= 4 && cols[3] == usb_if_name {
            return true;
        }
        return false;
    }
    false
}
