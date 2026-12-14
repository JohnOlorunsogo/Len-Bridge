//! Demand-driven resolution governor, Android thermal step-down ladder, and AIMD congestion
//! bitrate controller (`2–20 Mbps`).

use lensbridge_proto::{ThermalStatus, TransportKind, VideoCodec, VideoFormatSpec};
use serde::{Deserialize, Serialize};

/// Minimum target video encoder bitrate (`2.0 Mbps`).
pub const MIN_BITRATE_KBPS: u32 = 2_000;

/// Maximum target video encoder bitrate (`20.0 Mbps` over wired USB).
pub const MAX_USB_BITRATE_KBPS: u32 = 20_000;

/// Maximum target video encoder bitrate over 5 GHz Wi-Fi (`14.0 Mbps`).
pub const MAX_WIFI_5GHZ_BITRATE_KBPS: u32 = 14_000;

/// Maximum target video encoder bitrate over 2.4 GHz Wi-Fi (`6.0 Mbps`).
pub const MAX_WIFI_24GHZ_BITRATE_KBPS: u32 = 6_000;

/// Active `CMIOExtension` consumer demand surfaced via DAL properties `4cc_clnt_glob_0000` and
/// `4cc_fmti_glob_0000`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct ConsumerDemand {
    pub cmio_client_count: u32,
    pub companion_preview_open: bool,
    pub requested_width: u32,
    pub requested_height: u32,
    pub requested_fps: u32,
    /// When `true` and consumer asks for `3840x2160`, Android captures `1920x1080` and macOS
    /// upscales to 4K via `MetalFX` (`MTLFXSpatialScaler`) to save phone thermals and airtime.
    pub mac_metalfx_4k_upscale_enabled: bool,
    /// When `true` and consumer asks for `1920x1080` under thermal/Wi-Fi pressure, Android can
    /// capture `1280x720` and upscale on Mac via `VTLowLatencySuperResolutionScaler`.
    pub mac_vt_super_res_1080p_enabled: bool,
}

impl Default for ConsumerDemand {
    fn default() -> Self {
        Self {
            cmio_client_count: 0,
            companion_preview_open: false,
            requested_width: 1920,
            requested_height: 1080,
            requested_fps: 60,
            mac_metalfx_4k_upscale_enabled: true,
            mac_vt_super_res_1080p_enabled: true,
        }
    }
}

impl ConsumerDemand {
    /// Returns `true` when at least one video consumer (`Zoom`/`Meet`/`FaceTime` or Companion UI)
    /// needs active camera frames.
    pub const fn has_active_demand(&self) -> bool {
        self.cmio_client_count > 0 || self.companion_preview_open
    }
}

/// Output decision of [`StreamAbrGovernor`].
#[derive(Debug, Clone, PartialEq)]
pub struct GovernorDecision {
    /// `false` means put Android camera sensor to sleep (`Armed` 0 W idle).
    pub should_stream: bool,
    pub capture_spec: VideoFormatSpec,
}

/// Combined demand-driven capture resolution selector, thermal governor, and AIMD bitrate controller.
#[derive(Debug, Clone)]
pub struct StreamAbrGovernor {
    current_bitrate_kbps: u32,
    min_observed_rtt_us: Option<u32>,
    prefer_hevc: bool,
}

impl Default for StreamAbrGovernor {
    fn default() -> Self {
        Self::new(true)
    }
}

impl StreamAbrGovernor {
    /// Creates a new stream governor (`prefer_hevc = true` selects `VIDEO_CODEC_HEVC` primary).
    pub const fn new(prefer_hevc: bool) -> Self {
        Self {
            current_bitrate_kbps: 10_000,
            min_observed_rtt_us: None,
            prefer_hevc,
        }
    }

    /// Returns the current target bitrate in `kbps`.
    pub const fn current_bitrate_kbps(&self) -> u32 {
        self.current_bitrate_kbps
    }

    /// Evaluates consumer demand, transport capacity, network RTT/loss, and Android thermal status
    /// to compute the optimal Android `Camera2` + `MediaCodec` capture specification.
    pub fn evaluate(
        &mut self,
        demand: ConsumerDemand,
        transport: TransportKind,
        thermal: ThermalStatus,
        rtt_us: u32,
        packet_loss_ppm: u32,
    ) -> GovernorDecision {
        let should_stream = demand.has_active_demand();

        // 1. Start from consumer-requested dimensions & FPS (with MetalFX 4K offload).
        let (mut width, mut height) = if demand.requested_width >= 3840 {
            if demand.mac_metalfx_4k_upscale_enabled || !is_wired(transport) {
                (1920, 1080)
            } else {
                (3840, 2160)
            }
        } else if demand.requested_width <= 1280 {
            (1280, 720)
        } else {
            (1920, 1080)
        };
        let mut fps = demand.requested_fps.clamp(24, 60);

        // 2. Apply Android PowerManager thermal step-down ladder BEFORE OS thermal kill:
        //    4K60 -> 1080p60 -> 1080p30 -> 720p30.
        let thermal_bitrate_cap = match thermal {
            ThermalStatus::None | ThermalStatus::Light => u32::MAX,
            ThermalStatus::Moderate => {
                if width > 1920 {
                    width = 1920;
                    height = 1080;
                }
                10_000
            }
            ThermalStatus::Severe => {
                if width > 1920 {
                    width = 1920;
                    height = 1080;
                }
                fps = fps.min(30);
                if demand.mac_vt_super_res_1080p_enabled && width == 1920 {
                    width = 1280;
                    height = 720;
                }
                6_000
            }
            ThermalStatus::Critical => {
                width = 1280;
                height = 720;
                fps = fps.min(30);
                3_500
            }
        };

        // 3. Transport ceiling.
        let transport_ceiling = match transport {
            TransportKind::UsbAoa | TransportKind::UsbAdb | TransportKind::UsbNcm => {
                MAX_USB_BITRATE_KBPS
            }
            TransportKind::Wifi5ghz | TransportKind::Unspecified => MAX_WIFI_5GHZ_BITRATE_KBPS,
            TransportKind::Wifi24ghz => {
                fps = fps.min(30);
                if demand.mac_vt_super_res_1080p_enabled && width > 1280 {
                    width = 1280;
                    height = 720;
                }
                MAX_WIFI_24GHZ_BITRATE_KBPS
            }
        };

        // 4. AIMD Congestion control from RTT gradient & packet loss (ppm = parts per million;
        //    5_000 ppm = 0.5% loss, 20_000 ppm = 2.0% loss).
        if rtt_us > 0 {
            self.min_observed_rtt_us = Some(
                self.min_observed_rtt_us
                    .map_or(rtt_us, |prev| prev.min(rtt_us)),
            );
        }
        let rtt_queue_inflation_us = self
            .min_observed_rtt_us
            .map_or(0, |base| rtt_us.saturating_sub(base));

        let congested = packet_loss_ppm >= 5_000 || rtt_queue_inflation_us >= 15_000;
        if congested {
            self.current_bitrate_kbps = ((self.current_bitrate_kbps as u64 * 82) / 100) as u32;
        } else {
            self.current_bitrate_kbps = self.current_bitrate_kbps.saturating_add(450);
        }

        // Scale ceiling gently to resolution so 720p30 doesn't waste 20 Mbps.
        let resolution_ceiling = match (width, fps > 30) {
            (3840.., _) => 20_000,
            (1920.., true) => 14_000,
            (1920.., false) => 8_500,
            (_, true) => 7_500,
            (_, false) => 5_000,
        };

        let hard_cap = transport_ceiling
            .min(thermal_bitrate_cap)
            .min(resolution_ceiling)
            .max(MIN_BITRATE_KBPS);
        self.current_bitrate_kbps = self.current_bitrate_kbps.clamp(MIN_BITRATE_KBPS, hard_cap);

        let low_latency_fec = !is_wired(transport) || packet_loss_ppm > 0;
        let codec = if self.prefer_hevc {
            VideoCodec::Hevc as i32
        } else {
            VideoCodec::Avc as i32
        };

        GovernorDecision {
            should_stream,
            capture_spec: VideoFormatSpec {
                width,
                height,
                fps,
                target_bitrate_kbps: self.current_bitrate_kbps,
                codec,
                low_latency_fec,
            },
        }
    }

    /// Clamps bitrate immediately during a USB-to-Wi-Fi failover handover to prevent packet burst drops.
    pub fn clamp_for_wifi_failover(&mut self) {
        self.current_bitrate_kbps = self.current_bitrate_kbps.clamp(MIN_BITRATE_KBPS, 6_500);
        self.min_observed_rtt_us = None;
    }
}

#[inline]
const fn is_wired(transport: TransportKind) -> bool {
    matches!(
        transport,
        TransportKind::UsbAoa | TransportKind::UsbAdb | TransportKind::UsbNcm
    )
}
