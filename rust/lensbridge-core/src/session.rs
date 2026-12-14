//! Continuity session state machine orchestrating auto-wake, stationary lid-mount arming,
//! and sub-second USB <-> Wi-Fi mid-call failover.

use lensbridge_discovery::{TransportCandidate, select_primary_and_failover};
use lensbridge_proto::{ThermalStatus, TransportKind, VideoFormatSpec};
use serde::{Deserialize, Serialize};

use crate::abr::{ConsumerDemand, StreamAbrGovernor};

/// High-level Continuity lifecycle state shared across Rust core and Flutter UIs.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum SessionPhase {
    /// Disconnected / unmounted; `0 W` camera drain.
    Idle,
    /// Paired phone detected via USB, BLE mount gyro, or Armed OLED Dock; ready for instant `< 1s` wake.
    Armed,
    /// Executing `Noise_XXpsk3` / `Noise_IK` handshake and codec format negotiation.
    Negotiating,
    /// Actively streaming low-latency media over wired USB (`AOA 2.0`, `ADB`, or `CDC-NCM`).
    StreamingUsb,
    /// Actively streaming low-latency media over `5 GHz` / `2.4 GHz` Wi-Fi UDP (`DSCP CS4`).
    StreamingWifi,
    /// Mid-call hot handover after USB cable unplug while preserving `CMIOExtension` camera stream.
    FailoverHandover,
}

/// Commands emitted by [`ContinuitySessionMachine`] for the I/O runtime to execute.
#[derive(Debug, Clone, PartialEq)]
pub enum SessionCommand {
    /// Open control + media transport to `candidate`.
    ConnectTransport(TransportCandidate),
    /// Instruct Android to start `Camera2` + `MediaCodec` with `spec`.
    SendStartStream(VideoFormatSpec),
    /// Instruct Android to update capture resolution/FPS/bitrate dynamically.
    SendUpdateFormat(VideoFormatSpec),
    /// Instruct Android to emit an instant IDR keyframe (`PARAMETER_KEY_REQUEST_SYNC_FRAME`).
    SendRequestKeyframe(&'static str),
    /// Instruct Android to stop `Camera2` and return to `0 W` `Armed` standby.
    SendStopStream { enter_armed_standby: bool },
}

/// Deterministic Continuity session controller.
pub struct ContinuitySessionMachine {
    phase: SessionPhase,
    paired_device_id: Option<String>,
    active_candidate: Option<TransportCandidate>,
    backup_wifi_candidate: Option<TransportCandidate>,
    override_transport: Option<TransportKind>,
    control_link_connected: bool,
    demand: ConsumerDemand,
    stationary_mount_detected: bool,
    governor: StreamAbrGovernor,
}

impl Default for ContinuitySessionMachine {
    fn default() -> Self {
        Self::new()
    }
}

impl ContinuitySessionMachine {
    /// Creates an `Idle` Continuity session machine.
    pub fn new() -> Self {
        Self {
            phase: SessionPhase::Idle,
            paired_device_id: None,
            active_candidate: None,
            backup_wifi_candidate: None,
            override_transport: None,
            control_link_connected: false,
            demand: ConsumerDemand::default(),
            stationary_mount_detected: false,
            governor: StreamAbrGovernor::default(),
        }
    }

    /// Returns the current session lifecycle phase.
    pub const fn phase(&self) -> SessionPhase {
        self.phase
    }

    /// Returns the active transport kind if connected or negotiating.
    pub fn active_transport(&self) -> TransportKind {
        self.active_candidate
            .as_ref()
            .map(|c| c.transport)
            .or(self.override_transport)
            .unwrap_or(TransportKind::Unspecified)
    }

    /// Returns `true` when an authenticated control TCP link is currently open.
    pub const fn is_control_link_connected(&self) -> bool {
        self.control_link_connected
    }

    /// Sets the transport kind observed on an accepted inbound or outbound control socket.
    pub fn set_observed_transport(&mut self, transport: TransportKind) {
        self.override_transport = Some(transport);
    }

    /// Returns the current consumer demand snapshot.
    pub const fn demand(&self) -> ConsumerDemand {
        self.demand
    }

    /// Sets the pinned paired Android device identifier.
    pub fn set_paired_device(&mut self, device_id: impl Into<String>) {
        self.paired_device_id = Some(device_id.into());
    }

    /// Updates discovered USB/BLE/mDNS transport routes and handles automatic promotion or arming.
    pub fn update_discovered_candidates(
        &mut self,
        candidates: &[TransportCandidate],
    ) -> Vec<SessionCommand> {
        let mut cmds = Vec::new();
        let Some(ref target_id) = self.paired_device_id else {
            return cmds;
        };
        let (primary, backup_wifi) = select_primary_and_failover(candidates, target_id);
        self.backup_wifi_candidate = backup_wifi;

        match (self.phase, primary) {
            (SessionPhase::Idle, Some(best)) => {
                self.active_candidate = Some(best);
                self.phase = SessionPhase::Armed;
                if self.demand.has_active_demand() {
                    self.begin_negotiation(&mut cmds);
                }
            }
            (SessionPhase::Armed, None) => {
                if !self.stationary_mount_detected {
                    self.active_candidate = None;
                    self.phase = SessionPhase::Idle;
                }
            }
            (SessionPhase::Armed, Some(best)) => {
                self.active_candidate = Some(best);
                if self.demand.has_active_demand() {
                    self.begin_negotiation(&mut cmds);
                }
            }
            // Automatic mid-call promotion from Wi-Fi -> Wired USB when user plugs cable in!
            (SessionPhase::StreamingWifi, Some(best)) if best.is_wired_usb() => {
                self.active_candidate = Some(best.clone());
                self.phase = SessionPhase::Negotiating;
                cmds.push(SessionCommand::ConnectTransport(best));
            }
            _ => {}
        }
        cmds
    }

    /// Updates stationary landscape mount state reported by Android `CompanionBleService` gyro/gravity.
    pub fn on_stationary_mount_changed(&mut self, mounted: bool) -> Vec<SessionCommand> {
        self.stationary_mount_detected = mounted;
        let mut cmds = Vec::new();
        if mounted && self.phase == SessionPhase::Idle && self.paired_device_id.is_some() {
            self.phase = SessionPhase::Armed;
        }
        if mounted && self.phase == SessionPhase::Armed && self.demand.has_active_demand() {
            self.begin_negotiation(&mut cmds);
        }
        cmds
    }

    /// Handles `CMIOExtension` (`4cc_clnt_glob_0000`, `4cc_fmti_glob_0000`) or Companion preview demand changes.
    pub fn on_demand_changed(&mut self, new_demand: ConsumerDemand) -> Vec<SessionCommand> {
        self.demand = new_demand;
        let mut cmds = Vec::new();

        if self.demand.has_active_demand() {
            match self.phase {
                SessionPhase::Armed => {
                    if self.control_link_connected {
                        let transport = self.active_transport();
                        self.phase = if Self::is_wired_transport(transport) {
                            SessionPhase::StreamingUsb
                        } else {
                            SessionPhase::StreamingWifi
                        };
                        let decision = self.governor.evaluate(
                            self.demand,
                            transport,
                            ThermalStatus::None,
                            2_000,
                            0,
                        );
                        cmds.push(SessionCommand::SendStartStream(decision.capture_spec));
                    } else {
                        self.begin_negotiation(&mut cmds);
                    }
                }
                SessionPhase::StreamingUsb | SessionPhase::StreamingWifi => {
                    let decision = self.governor.evaluate(
                        self.demand,
                        self.active_transport(),
                        ThermalStatus::None,
                        2_000,
                        0,
                    );
                    cmds.push(SessionCommand::SendUpdateFormat(decision.capture_spec));
                }
                _ => {}
            }
        } else if matches!(
            self.phase,
            SessionPhase::StreamingUsb | SessionPhase::StreamingWifi | SessionPhase::Negotiating
        ) {
            self.phase = SessionPhase::Armed;
            cmds.push(SessionCommand::SendStopStream {
                enter_armed_standby: true,
            });
        }
        cmds
    }

    /// Called once the Noise handshake completes on the active control channel.
    pub fn on_handshake_established(&mut self) -> Vec<SessionCommand> {
        let mut cmds = Vec::new();
        self.control_link_connected = true;
        let transport = self.active_transport();
        let was_failover = self.phase == SessionPhase::FailoverHandover;
        self.phase = if Self::is_wired_transport(transport) {
            SessionPhase::StreamingUsb
        } else {
            SessionPhase::StreamingWifi
        };

        let decision = self
            .governor
            .evaluate(self.demand, transport, ThermalStatus::None, 3_000, 0);
        if decision.should_stream {
            cmds.push(SessionCommand::SendStartStream(decision.capture_spec));
            if was_failover {
                cmds.push(SessionCommand::SendRequestKeyframe("usb_to_wifi_failover"));
            }
        } else {
            self.phase = SessionPhase::Armed;
        }
        cmds
    }

    /// Handles unexpected wired USB disconnect mid-stream by failing over immediately to pre-ranked
    /// 5 GHz / 2.4 GHz Wi-Fi without dropping the macOS virtual camera stream.
    pub fn on_active_transport_disconnected(&mut self) -> Vec<SessionCommand> {
        let mut cmds = Vec::new();
        self.control_link_connected = false;
        if matches!(
            self.phase,
            SessionPhase::StreamingUsb | SessionPhase::Negotiating
        ) {
            if let Some(wifi) = self.backup_wifi_candidate.clone() {
                self.phase = SessionPhase::FailoverHandover;
                self.active_candidate = Some(wifi.clone());
                self.governor.clamp_for_wifi_failover();
                cmds.push(SessionCommand::ConnectTransport(wifi));
                return cmds;
            }
        }
        self.override_transport = None;
        self.phase = if self.paired_device_id.is_some() {
            SessionPhase::Armed
        } else {
            SessionPhase::Idle
        };
        cmds
    }

    /// Transitions the Android client-side session machine when an outbound Noise control link
    /// connects to a macOS host.
    pub fn on_client_connected(&mut self, host_id: impl Into<String>, transport: TransportKind) {
        self.paired_device_id = Some(host_id.into());
        self.override_transport = Some(transport);
        self.control_link_connected = true;
        self.phase = SessionPhase::Armed;
    }

    /// Transitions the Android client-side session machine into active streaming upon receiving
    /// `StartStream` from macOS.
    pub fn on_client_stream_started(&mut self, width: u32, height: u32, fps: u32) {
        if width > 0 && height > 0 {
            self.demand.requested_width = width;
            self.demand.requested_height = height;
        }
        if fps > 0 {
            self.demand.requested_fps = fps;
        }
        self.control_link_connected = true;
        self.phase = if Self::is_wired_transport(self.active_transport()) {
            SessionPhase::StreamingUsb
        } else {
            SessionPhase::StreamingWifi
        };
    }

    /// Updates the Android client-side negotiated format metadata on `UpdateStreamFormat`.
    pub fn on_client_format_updated(&mut self, width: u32, height: u32, fps: u32) {
        if width > 0 && height > 0 {
            self.demand.requested_width = width;
            self.demand.requested_height = height;
        }
        if fps > 0 {
            self.demand.requested_fps = fps;
        }
    }

    /// Transitions the Android client-side session machine back to `Armed` standby on `StopStream`.
    pub fn on_client_stream_stopped(&mut self) {
        self.phase = if self.control_link_connected || self.paired_device_id.is_some() {
            SessionPhase::Armed
        } else {
            SessionPhase::Idle
        };
    }

    /// Transitions the Android client-side session machine when the TCP control link to macOS drops.
    pub fn on_client_disconnected(&mut self) {
        self.control_link_connected = false;
        self.override_transport = None;
        self.phase = SessionPhase::Idle;
    }

    fn is_wired_transport(transport: TransportKind) -> bool {
        matches!(
            transport,
            TransportKind::UsbAoa | TransportKind::UsbAdb | TransportKind::UsbNcm
        )
    }

    /// Processes periodic telemetry from Android + reassembler to adjust target bitrate/resolution.
    pub fn on_telemetry_tick(
        &mut self,
        thermal: ThermalStatus,
        rtt_us: u32,
        packet_loss_ppm: u32,
    ) -> Option<SessionCommand> {
        if !matches!(
            self.phase,
            SessionPhase::StreamingUsb | SessionPhase::StreamingWifi
        ) {
            return None;
        }
        let prev_bitrate = self.governor.current_bitrate_kbps();
        let decision = self.governor.evaluate(
            self.demand,
            self.active_transport(),
            thermal,
            rtt_us,
            packet_loss_ppm,
        );
        if decision.capture_spec.target_bitrate_kbps.abs_diff(prev_bitrate) >= 300
            || thermal >= ThermalStatus::Moderate
        {
            Some(SessionCommand::SendUpdateFormat(decision.capture_spec))
        } else {
            None
        }
    }

    fn begin_negotiation(&mut self, cmds: &mut Vec<SessionCommand>) {
        if let Some(cand) = self.active_candidate.clone() {
            self.phase = SessionPhase::Negotiating;
            cmds.push(SessionCommand::ConnectTransport(cand));
        }
    }
}
