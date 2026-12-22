//! Live multi-threaded Rust control & media runtime powering both macOS Host and Android Companion.

use std::collections::{BTreeSet, VecDeque};
use std::io::{Read, Write};
use std::net::{IpAddr, SocketAddr, TcpListener, TcpStream, UdpSocket};
use std::sync::atomic::{AtomicBool, AtomicU16, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use bytes::BytesMut;
use lensbridge_core::{
    ContinuitySessionMachine, KalmanClockSynchronizer, SessionCommand, SessionPhase,
};
use lensbridge_crypto::{
    ControlCipher, MediaCipherSuite, MediaDirection, NoiseControlHandshake, QrPairingPayload,
    StaticIdentity,
    StatelessMediaOpener, StatelessMediaSealer, decode_exact_32, generate_media_seed,
};
use lensbridge_discovery::{
    BleProximityEndpoint, LENSBRIDGE_BLE_SERVICE_UUID, MdnsDiscoveryAgent, MdnsHostRecord,
};
use lensbridge_proto::control::control_envelope::Payload;
use lensbridge_proto::{
    CapabilitiesReport, ControlEnvelope, LensCapability, PairConfirm, PairInit, RequestKeyframe, SetDeskView, SetExposureCompensation,
    SetLens, SetOledBlackout, SetZoomRatio, StartStream, StopStream, ThermalStatus, ToggleTorch,
    TransportKind, UpdateStreamFormat, VideoFormatSpec, encode_framed_envelope,
    try_decode_framed_envelope,
};
use lensbridge_transport::audio::{
    AudioLossRecovery, AudioPlayout, PlayoutTick,
    LowLatencyOpusDecoder, LowLatencyOpusEncoder, OPUS_FRAME_SAMPLES_PER_CH,
};
use lensbridge_transport::bitstream::{BitstreamConverter, unpack_video_access_unit};
use lensbridge_transport::header::{RotationQuadrant, StreamId, WireCodecId};
use lensbridge_transport::pacer::{
    MediaPacketizer, OutboundFrameMeta, configure_low_latency_udp_socket,
};
use lensbridge_transport::reassembly::{MediaReassembler, ReassemblerConfig, RecoveryAction};
use lensbridge_transport::usb_adb::{DEFAULT_LENSBRIDGE_USB_PORT, PureRustAdbClient};
use lensbridge_transport::usb_aoa::{UsbMuxChannel, encode_usb_mux_frame, try_decode_usb_mux_frame};

use crate::secure_control::{read_next_sealed_envelope, seal_envelope, try_open_envelope};
use crate::api::{
    FfiAndroidHardwareCommand, FfiDiscoveredPeer, FfiIdentityBundle, FfiQrPairingTicket,
    FfiSessionStatus,
};
use crate::c_media::{
    dispatch_video_frame_to_native_sink, set_audio_shm_stream_active, write_decoded_audio_to_shm,
};

/// Returns the singleton process-wide [`BridgeRuntime`].
pub(crate) fn global_runtime() -> &'static Arc<BridgeRuntime> {
    static RT: OnceLock<Arc<BridgeRuntime>> = OnceLock::new();
    RT.get_or_init(|| Arc::new(BridgeRuntime::new()))
}

/// Where the phone sends its sealed media datagrams.
#[derive(Clone)]
enum MediaLink {
    /// UDP straight to the Mac (Wi-Fi).
    Udp { socket: Arc<UdpSocket>, peer: SocketAddr },
    /// USB: `adb reverse` only forwards TCP, so datagrams travel as length-prefixed frames on
    /// one TCP stream to the Mac's tunnel port. They stay AES-GCM sealed exactly as over UDP.
    Tunnel(Arc<Mutex<TcpStream>>),
}

impl MediaLink {
    fn send(&self, datagram: &[u8]) {
        match self {
            MediaLink::Udp { socket, peer } => {
                let _ = socket.send_to(datagram, *peer);
            }
            MediaLink::Tunnel(stream) => {
                if let Ok(frame) = encode_usb_mux_frame(UsbMuxChannel::Media, datagram) {
                    if let Ok(mut stream) = stream.lock() {
                        let _ = stream.write_all(&frame);
                    }
                }
            }
        }
    }
}

#[allow(dead_code)]
struct ActiveSenderMedia {
    /// Shared so datagrams are sent (and paced) after `sender_media` is unlocked.
    link: MediaLink,
    hevc_converter: BitstreamConverter,
    avc_converter: BitstreamConverter,
    opus_encoder: LowLatencyOpusEncoder,
    audio_staging_f32: Vec<f32>,
    packetizer: MediaPacketizer,
    enable_xor_fec: bool,
}

struct RuntimeInner {
    device_name: String,
    identity: StaticIdentity,
    control_port: u16,
    media_udp_port: u16,
    active_qr_psk: Option<[u8; 32]>,
    paired_peer_name: Option<String>,
    paired_peer_pub: Option<[u8; 32]>,
    /// macOS: phone static keys allowed to reconnect with `Noise_IK`. QR pairing (which proves
    /// possession of the on-screen PSK) adds to it. `None` = not configured by the app yet:
    /// the first IK peer is trusted and pinned (migration for Macs paired before pinning).
    trusted_peer_keys: Option<BTreeSet<[u8; 32]>>,
    /// Android: this phone's capabilities, (re)sent to the Mac on every connection.
    local_capabilities: Option<CapabilitiesReport>,
    /// macOS: lenses the connected phone reported.
    peer_lenses: Vec<LensCapability>,
    session: ContinuitySessionMachine,
    battery_percent: u32,
    is_charging: bool,
    thermal_status: ThermalStatus,
    rtt_us: u32,
    packet_loss_ppm: u32,
    bitrate_kbps: u32,
    /// Video frame rate measured on this node: frames encoded and sent (Android) or frames
    /// received and handed to VideoToolbox (macOS). Reads as 0 once frames stop arriving.
    fps: f32,
    /// Encoder frame rate reported by the paired Android phone in `DeviceTelemetry` (macOS only).
    peer_encoded_fps: f32,
    last_video_frame_at: Option<Instant>,
    active_lens_id: String,
    active_zoom_ratio: f32,
    exposure_ev: f32,
    torch_enabled: bool,
    desk_view_enabled: bool,
    oled_blackout_enabled: bool,
    stationary_mount_active: bool,
    control_tx_queue: VecDeque<ControlEnvelope>,
    /// Wakes the control writer thread whenever `control_tx_queue` gains an envelope or the
    /// active control connection changes. Always waited on with the `inner` mutex.
    control_tx_cv: Arc<Condvar>,
    next_control_seq: u64,
    active_control_gen: u64,
    video_fps_window_start: Instant,
    video_fps_frame_count: u32,
    android_hw_commands: VecDeque<FfiAndroidHardwareCommand>,
    mdns_agent: Option<MdnsDiscoveryAgent>,
}

/// Thread-safe Rust control and media orchestrator shared by FRB, Swift C-ABI, and Kotlin JNI.
pub(crate) struct BridgeRuntime {
    started_at: Instant,
    listeners_running: AtomicBool,
    inner: Mutex<RuntimeInner>,
    sender_media: Mutex<Option<ActiveSenderMedia>>,
    /// Idle time after which the control writer sends a keepalive (`ClockPing` on macOS,
    /// `DeviceTelemetry` on Android).
    heartbeat_interval_ms: AtomicU64,
    /// A control link with no inbound bytes for this long is treated as dead, even if TCP has
    /// not noticed (Wi-Fi drop, Mac asleep or quit without FIN): Android stops streaming UDP.
    liveness_timeout_ms: AtomicU64,
    /// How long `spawn_host_listeners` waits for the fixed ports before using random ones.
    preferred_port_wait_ms: AtomicU64,
    /// Whether a failed reconnect looks the Mac up over mDNS. Off in unit tests so they never
    /// browse (and dial) real LensBridge hosts on the developer's network.
    mdns_reconnect_fallback: AtomicBool,
    /// Mac: loopback TCP port accepting tunnelled media from USB phones (0 until bound).
    media_tunnel_port: AtomicU16,
    /// Mac: whether phones that connect over loopback are told to tunnel media. Off in unit
    /// tests, whose phones also connect over loopback but exercise the UDP path.
    media_tunnel_enabled: AtomicBool,
    /// Mac: whether to install `adb reverse` for attached phones. Off in unit tests so they
    /// never touch a developer's real ADB server or phone.
    adb_reverse_enabled: AtomicBool,
    /// Mac: media datagrams received through the USB tunnel (for tests and diagnostics).
    tunnel_datagrams_received: AtomicU64,
    /// Mac: received audio, from loss recovery to the Mac-clocked virtual mic playout.
    audio_rx: Mutex<MacAudioRx>,
    /// Test hook: stop sending keepalives to simulate a peer that went silent.
    #[cfg(test)]
    suppress_heartbeats: AtomicBool,
}

/// The Mac's received-audio state: FEC/PLC across lost frames, then the drift buffer the
/// playout clock drains into the virtual microphone.
struct MacAudioRx {
    recovery: AudioLossRecovery,
    playout: AudioPlayout,
    /// 20 ms blocks handed to the playout (received, FEC-rebuilt or concealed).
    blocks_received: u64,
}

impl MacAudioRx {
    fn new() -> Self {
        Self {
            recovery: AudioLossRecovery::new(),
            playout: AudioPlayout::new(1, AUDIO_IDLE_AFTER),
            blocks_received: 0,
        }
    }
}

/// Silence after which the virtual microphone is marked inactive.
const AUDIO_IDLE_AFTER: Duration = Duration::from_millis(500);

/// Control protocol spoken by this build. Version 2 encrypts every envelope after the Noise
/// handshake ([`crate::secure_control`]); version-1 peers sent them in plaintext.
const CONTROL_PROTOCOL_VERSION: u32 = 2;

/// How often the Mac turns reassembler counters into a loss figure for bitrate control.
const LOSS_REPORT_INTERVAL: Duration = Duration::from_millis(500);

/// Default keepalive interval for an idle control link.
const CONTROL_HEARTBEAT_INTERVAL_MS: u64 = 1_000;
/// Default silence after which a control link is considered dead.
const CONTROL_LIVENESS_TIMEOUT_MS: u64 = 5_000;

impl BridgeRuntime {
    fn new() -> Self {
        let identity = StaticIdentity::generate().expect("CSPRNG static identity");
        Self {
            started_at: Instant::now(),
            listeners_running: AtomicBool::new(false),
            inner: Mutex::new(RuntimeInner {
                device_name: "LensBridge Node".to_string(),
                identity,
                control_port: DEFAULT_LENSBRIDGE_USB_PORT,
                media_udp_port: DEFAULT_LENSBRIDGE_USB_PORT + 1,
                active_qr_psk: None,
                paired_peer_name: None,
                paired_peer_pub: None,
                trusted_peer_keys: None,
                local_capabilities: None,
                peer_lenses: Vec::new(),
                session: ContinuitySessionMachine::new(),
                battery_percent: 100,
                is_charging: false,
                thermal_status: ThermalStatus::None,
                rtt_us: 0,
                packet_loss_ppm: 0,
                bitrate_kbps: 10_000,
                fps: 0.0,
                peer_encoded_fps: 0.0,
                last_video_frame_at: None,
                active_lens_id: "0".to_string(),
                active_zoom_ratio: 1.0,
                exposure_ev: 0.0,
                torch_enabled: false,
                desk_view_enabled: false,
                oled_blackout_enabled: false,
                stationary_mount_active: false,
                control_tx_queue: VecDeque::new(),
                control_tx_cv: Arc::new(Condvar::new()),
                next_control_seq: 1,
                active_control_gen: 0,
                video_fps_window_start: Instant::now(),
                video_fps_frame_count: 0,
                android_hw_commands: VecDeque::new(),
                mdns_agent: None,
            }),
            sender_media: Mutex::new(None),
            heartbeat_interval_ms: AtomicU64::new(CONTROL_HEARTBEAT_INTERVAL_MS),
            liveness_timeout_ms: AtomicU64::new(CONTROL_LIVENESS_TIMEOUT_MS),
            // Test builds run many runtimes in one process; only the first can own the ports.
            preferred_port_wait_ms: AtomicU64::new(if cfg!(test) {
                0
            } else {
                PREFERRED_PORT_BIND_WAIT.as_millis() as u64
            }),
            mdns_reconnect_fallback: AtomicBool::new(!cfg!(test)),
            media_tunnel_port: AtomicU16::new(0),
            media_tunnel_enabled: AtomicBool::new(!cfg!(test)),
            adb_reverse_enabled: AtomicBool::new(!cfg!(test)),
            tunnel_datagrams_received: AtomicU64::new(0),
            audio_rx: Mutex::new(MacAudioRx::new()),
            #[cfg(test)]
            suppress_heartbeats: AtomicBool::new(false),
        }
    }

    fn heartbeat_interval(&self) -> Duration {
        Duration::from_millis(self.heartbeat_interval_ms.load(Ordering::Relaxed))
    }

    fn liveness_timeout(&self) -> Duration {
        Duration::from_millis(self.liveness_timeout_ms.load(Ordering::Relaxed))
    }

    fn heartbeats_suppressed(&self) -> bool {
        #[cfg(test)]
        {
            self.suppress_heartbeats.load(Ordering::Relaxed)
        }
        #[cfg(not(test))]
        {
            false
        }
    }

    #[cfg(test)]
    pub(crate) fn new_for_test() -> Arc<Self> {
        Arc::new(Self::new())
    }

    fn mono_us(&self) -> u64 {
        self.started_at.elapsed().as_micros() as u64
    }

    fn mono_ns(&self) -> u64 {
        self.started_at.elapsed().as_nanos() as u64
    }

    pub(crate) fn init_node(
        self: &Arc<Self>,
        device_name: String,
        persisted_priv_b64: Option<String>,
        persisted_pub_b64: Option<String>,
        start_host_listeners: bool,
    ) -> Result<FfiIdentityBundle, String> {
        let identity = match (persisted_priv_b64, persisted_pub_b64) {
            (Some(priv_b64), Some(pub_b64)) if !priv_b64.is_empty() && !pub_b64.is_empty() => {
                let priv_k = decode_exact_32(&priv_b64).map_err(|e| e.to_string())?;
                let pub_k = decode_exact_32(&pub_b64).map_err(|e| e.to_string())?;
                StaticIdentity::from_slices(&priv_k, &pub_k).map_err(|e| e.to_string())?
            }
            _ => StaticIdentity::generate().map_err(|e| e.to_string())?,
        };

        let priv_out = URL_SAFE_NO_PAD.encode(identity.private_key());
        let pub_out = identity.public_key_b64();
        let fp = identity.public_fingerprint();

        {
            let mut guard = self.inner.lock().expect("runtime mutex");
            guard.device_name = device_name.clone();
            guard.identity = identity;
        }

        if start_host_listeners && !self.listeners_running.swap(true, Ordering::SeqCst) {
            self.spawn_host_listeners()?;
        }

        let guard = self.inner.lock().expect("runtime mutex");
        Ok(FfiIdentityBundle {
            private_key_b64: priv_out,
            public_key_b64: pub_out,
            public_fingerprint: fp,
            control_port: guard.control_port,
            media_udp_port: guard.media_udp_port,
        })
    }

    fn spawn_host_listeners(self: &Arc<Self>) -> Result<(), String> {
        // Paired phones reconnect to the port saved at pairing time, so wait for a previous
        // instance to release it rather than silently moving to a random port.
        let tcp_listener = bind_preferred_port(
            DEFAULT_LENSBRIDGE_USB_PORT,
            Duration::from_millis(self.preferred_port_wait_ms.load(Ordering::Relaxed)),
            |port| TcpListener::bind(("0.0.0.0", port)),
        )
        .map_err(|e| format!("failed to bind control TCP socket: {e}"))?;
        let control_port = tcp_listener
            .local_addr()
            .map_err(|e| e.to_string())?
            .port();

        let udp_socket = bind_preferred_port(
            DEFAULT_LENSBRIDGE_USB_PORT + 1,
            Duration::from_millis(self.preferred_port_wait_ms.load(Ordering::Relaxed)),
            |port| UdpSocket::bind(("0.0.0.0", port)),
        )
        .map_err(|e| format!("failed to bind media UDP socket: {e}"))?;
        let _ = configure_low_latency_udp_socket(&udp_socket);
        let media_udp_port = udp_socket.local_addr().map_err(|e| e.to_string())?.port();

        {
            let mut guard = self.inner.lock().expect("runtime mutex");
            guard.control_port = control_port;
            guard.media_udp_port = media_udp_port;
            if let Ok(mut mdns) = MdnsDiscoveryAgent::new() {
                let fp = guard.identity.public_fingerprint();
                let name = guard.device_name.clone();
                // Advertised with every LAN address so a phone whose saved IP went stale can
                // find this Mac again by its key fingerprint.
                let _ = mdns.advertise_host(&fp, &name, &fp, control_port, media_udp_port);
                guard.mdns_agent = Some(mdns);
            }
        }

        let shared_rx: Arc<Mutex<Option<(MediaReassembler, KalmanClockSynchronizer, LowLatencyOpusDecoder)>>> =
            Arc::new(Mutex::new(None));

        // Spawn UDP media receiver thread.
        let rt_udp = Arc::clone(self);
        let rx_udp = Arc::clone(&shared_rx);
        thread::Builder::new()
            .name("lensbridge-udp-rx".into())
            .spawn(move || {
                let _ = udp_socket.set_read_timeout(Some(Duration::from_millis(4)));
                let mut buf = [0u8; 2048];
                let mut last_loss_report = Instant::now();
                loop {
                    if last_loss_report.elapsed() >= LOSS_REPORT_INTERVAL {
                        last_loss_report = Instant::now();
                        let mut guard = rx_udp.lock().expect("rx mutex");
                        if let Some((ref mut reasm, _, _)) = *guard {
                            // ~30 packets minimum so a near-idle stream never reports noise.
                            if let Some(ppm) = reasm.take_interval_loss_ppm(30) {
                                rt_udp.record_receiver_loss(ppm);
                            }
                        }
                    }
                    let now_us = rt_udp.mono_us();
                    // Frame/audio PTS are mapped onto the host clock CoreMedia, CMIO and the
                    // HAL audio driver use, not this process's start-relative clock.
                    let now_ns = host_clock_ns();
                    match udp_socket.recv_from(&mut buf) {
                        Ok((n, _peer)) => {
                            rt_udp.ingest_media_datagram(&rx_udp, &buf[..n], now_us, now_ns);
                        }
                        Err(_) => {
                            let mut guard = rx_udp.lock().expect("rx mutex");
                            if let Some((ref mut reasm, ref mut clk, ref mut opus_dec)) = *guard {
                                let step = reasm.poll_timers(now_us);
                                if !step.actions.is_empty() || !step.frames.is_empty() {
                                    rt_udp.handle_reassembly_step(
                                        step, clk, opus_dec, now_us, now_ns,
                                    );
                                }
                            }
                        }
                    }
                }
            })
            .map_err(|e| e.to_string())?;

        // Spawn TCP Noise control acceptor thread.
        let rt_tcp = Arc::clone(self);
        let rx_tcp = Arc::clone(&shared_rx);
        thread::Builder::new()
            .name("lensbridge-ctrl-accept".into())
            .spawn(move || {
                for incoming in tcp_listener.incoming().flatten() {
                    let rt_conn = Arc::clone(&rt_tcp);
                    let rx_conn = Arc::clone(&rx_tcp);
                    let _ = thread::spawn(move || {
                        let _ = rt_conn.serve_inbound_control_connection(incoming, rx_conn);
                    });
                }
            })
            .map_err(|e| e.to_string())?;

        // USB media tunnel: loopback only, since it is reached through `adb reverse`.
        let tunnel_listener = bind_preferred_port(
            media_udp_port,
            Duration::from_millis(self.preferred_port_wait_ms.load(Ordering::Relaxed)),
            |port| TcpListener::bind(("127.0.0.1", port)),
        )
        .map_err(|e| format!("failed to bind USB media tunnel socket: {e}"))?;
        let tunnel_port = tunnel_listener.local_addr().map_err(|e| e.to_string())?.port();
        self.media_tunnel_port.store(tunnel_port, Ordering::Relaxed);
        let rt_tunnel = Arc::clone(self);
        let rx_tunnel = Arc::clone(&shared_rx);
        thread::Builder::new()
            .name("lensbridge-usb-tunnel-accept".into())
            .spawn(move || {
                for incoming in tunnel_listener.incoming().flatten() {
                    let rt_conn = Arc::clone(&rt_tunnel);
                    let rx_conn = Arc::clone(&rx_tunnel);
                    let _ = thread::spawn(move || rt_conn.serve_media_tunnel(incoming, &rx_conn));
                }
            })
            .map_err(|e| e.to_string())?;

        let rt_audio = Arc::clone(self);
        thread::Builder::new()
            .name("lensbridge-audio-playout".into())
            .spawn(move || rt_audio.run_audio_playout_clock())
            .map_err(|e| e.to_string())?;

        let rt_adb = Arc::clone(self);
        thread::Builder::new()
            .name("lensbridge-adb-reverse".into())
            .spawn(move || rt_adb.run_adb_reverse_watcher(control_port, tunnel_port))
            .map_err(|e| e.to_string())?;

        Ok(())
    }

    /// Mac: writes exactly one 20 ms block of received audio to the virtual microphone every
    /// 20 ms of host time. The HAL driver reads on the same clock, so its buffering stays put
    /// while the drift buffer absorbs the phone's clock drift and network jitter.
    fn run_audio_playout_clock(&self) {
        let period = Duration::from_millis(20);
        let mut next = Instant::now() + period;
        loop {
            let now = Instant::now();
            if next > now {
                thread::sleep(next - now);
            } else if now - next > period * 5 {
                // Asleep or stalled: resynchronise rather than burst-writing to catch up.
                next = now;
            }
            next += period;
            let tick = self.audio_rx.lock().expect("audio rx mutex").playout.tick(Instant::now());
            match tick {
                PlayoutTick::Play(block) => {
                    write_decoded_audio_to_shm(&block, host_clock_ns());
                    set_audio_shm_stream_active(true);
                }
                PlayoutTick::Stopped => set_audio_shm_stream_active(false),
                PlayoutTick::Idle => {}
            }
        }
    }

    /// Feeds one sealed media datagram (from UDP or the USB tunnel) to the reassembler.
    fn ingest_media_datagram(
        &self,
        shared_rx: &Mutex<Option<(MediaReassembler, KalmanClockSynchronizer, LowLatencyOpusDecoder)>>,
        datagram: &[u8],
        now_us: u64,
        now_ns: u64,
    ) {
        let mut guard = shared_rx.lock().expect("rx mutex");
        if let Some((ref mut reasm, ref mut clk, ref mut opus_dec)) = *guard {
            if let Ok(step) = reasm.ingest_packet(now_us, datagram) {
                self.handle_reassembly_step(step, clk, opus_dec, now_us, now_ns);
            }
        }
    }

    /// Reads tunnelled media frames from one USB phone until it disconnects.
    fn serve_media_tunnel(
        &self,
        mut stream: TcpStream,
        shared_rx: &Mutex<Option<(MediaReassembler, KalmanClockSynchronizer, LowLatencyOpusDecoder)>>,
    ) {
        let _ = stream.set_nodelay(true);
        let mut buf = BytesMut::with_capacity(64 * 1024);
        let mut chunk = [0u8; 16 * 1024];
        loop {
            let n = match stream.read(&mut chunk) {
                Ok(0) | Err(_) => return,
                Ok(n) => n,
            };
            buf.extend_from_slice(&chunk[..n]);
            loop {
                match try_decode_usb_mux_frame(&buf) {
                    Ok(Some((channel, payload, used))) => {
                        if channel == UsbMuxChannel::Media {
                            self.tunnel_datagrams_received.fetch_add(1, Ordering::Relaxed);
                            self.ingest_media_datagram(
                                shared_rx,
                                payload,
                                self.mono_us(),
                                host_clock_ns(),
                            );
                        }
                        let _ = buf.split_to(used);
                    }
                    Ok(None) => break,
                    // Not our framing: drop the connection rather than guess at boundaries.
                    Err(_) => return,
                }
            }
        }
    }

    /// Every couple of seconds, installs `adb reverse` for control and the media tunnel on each
    /// newly attached phone with USB debugging, so a cabled phone reaches this Mac at
    /// `127.0.0.1`. Needs an ADB server (Android Studio or `adb start-server`); without one this
    /// costs a refused loopback connection per tick.
    fn run_adb_reverse_watcher(&self, control_port: u16, tunnel_port: u16) {
        let adb = PureRustAdbClient::default();
        let mut reversed: BTreeSet<String> = BTreeSet::new();
        loop {
            if self.adb_reverse_enabled.load(Ordering::Relaxed) {
                if let Ok(devices) = adb.list_devices(Duration::from_millis(250)) {
                    let online: BTreeSet<String> = devices
                        .into_iter()
                        .filter(|d| d.state == "device")
                        .map(|d| d.serial)
                        .collect();
                    // Forget unplugged phones so a replug installs the reverse again.
                    reversed.retain(|serial| online.contains(serial));
                    for serial in online {
                        if reversed.contains(&serial) {
                            continue;
                        }
                        let timeout = Duration::from_millis(500);
                        let ok = adb
                            .reverse_forward(&serial, control_port, control_port, timeout)
                            .and_then(|()| {
                                adb.reverse_forward(&serial, tunnel_port, tunnel_port, timeout)
                            });
                        if ok.is_ok() {
                            reversed.insert(serial);
                        }
                    }
                }
            }
            thread::sleep(ADB_REVERSE_POLL_INTERVAL);
        }
    }

    /// The tunnel port to offer a phone, or 0 for UDP. Only a phone on loopback (through
    /// `adb reverse`) can reach the tunnel.
    fn tunnel_port_for(&self, observed_transport: TransportKind) -> u32 {
        if observed_transport == TransportKind::UsbAdb
            && self.media_tunnel_enabled.load(Ordering::Relaxed)
        {
            u32::from(self.media_tunnel_port.load(Ordering::Relaxed))
        } else {
            0
        }
    }

    fn serve_inbound_control_connection(
        self: &Arc<Self>,
        mut stream: TcpStream,
        shared_rx: Arc<
            Mutex<Option<(MediaReassembler, KalmanClockSynchronizer, LowLatencyOpusDecoder)>>,
        >,
    ) -> Result<(), String> {
        let _ = stream.set_nodelay(true);
        let _ = stream.set_read_timeout(Some(Duration::from_secs(5)));
        let _ = stream.set_write_timeout(Some(Duration::from_secs(5)));
        let mut rx_buf = BytesMut::with_capacity(8192);

        let first_env = read_next_envelope(&mut stream, &mut rx_buf)?;
        let Payload::PairInit(pair_init) = first_env
            .payload
            .ok_or_else(|| "empty initial envelope".to_string())?
        else {
            return Err("expected PairInit handshake start".into());
        };
        if pair_init.protocol_version < CONTROL_PROTOCOL_VERSION {
            return Err(format!(
                "phone speaks control protocol v{}, v{CONTROL_PROTOCOL_VERSION} required: update the Android app",
                pair_init.protocol_version
            ));
        }

        let (local_id, active_psk, udp_port, host_name) = {
            let g = self.inner.lock().expect("runtime mutex");
            (
                g.identity.clone(),
                g.active_qr_psk,
                g.media_udp_port,
                g.device_name.clone(),
            )
        };

        let observed_transport = stream
            .peer_addr()
            .ok()
            .map(|a| {
                if a.ip().is_loopback() {
                    TransportKind::UsbAdb
                } else {
                    TransportKind::Wifi5ghz
                }
            })
            .unwrap_or(TransportKind::Wifi5ghz);

        // Noise_XXpsk3 msg1 (-> e) is 32 bytes; Noise_IK msg1 (-> e, es, s, ss + 32B seed + 32B tags)
        // is 128 bytes. Auto-dispatch by payload length so an active QR ticket on macOS never breaks
        // 1-RTT Noise_IK reconnects from already-paired Android phones.
        let is_xxpsk3_pairing =
            active_psk.is_some() && pair_init.noise_handshake_msg.len() <= 48;
        let completed = if is_xxpsk3_pairing {
            let psk = active_psk.expect("checked active_psk");
            // 3-message Noise_XXpsk3 pairing flow:
            let mut hs = NoiseControlHandshake::new_pairing_responder(&local_id, &psk)
                .map_err(|e| e.to_string())?;
            hs.read_message(&pair_init.noise_handshake_msg)
                .map_err(|e| e.to_string())?;
            let msg2 = hs.write_message(b"").map_err(|e| e.to_string())?;

            let reply = ControlEnvelope {
                seq: 1,
                sent_mono_us: self.mono_us(),
                payload: Some(Payload::PairConfirm(PairConfirm {
                    device_id: local_id.public_fingerprint(),
                    device_name: host_name,
                    noise_handshake_msg: msg2,
                    udp_media_port: udp_port as u32,
                    session_tag: 0,
                    media_tunnel_port: self.tunnel_port_for(observed_transport),
                })),
            };
            stream
                .write_all(&encode_framed_envelope(&reply).map_err(|e| e.to_string())?)
                .map_err(|e| e.to_string())?;

            let env3 = read_next_envelope(&mut stream, &mut rx_buf)?;
            let Payload::PairInit(msg3_wrap) = env3
                .payload
                .ok_or_else(|| "missing msg3 payload".to_string())?
            else {
                return Err("expected msg3 PairInit".into());
            };
            let seed_vec = hs
                .read_message(&msg3_wrap.noise_handshake_msg)
                .map_err(|e| e.to_string())?;
            if seed_vec.len() != 32 {
                return Err("invalid 32-byte media_seed in handshake".into());
            }
            let mut seed = [0u8; 32];
            seed.copy_from_slice(&seed_vec);
            hs.into_completed(&seed, None).map_err(|e| e.to_string())?
        } else {
            // 1-RTT Noise_IK trusted reconnect:
            let mut hs =
                NoiseControlHandshake::new_ik_responder(&local_id).map_err(|e| e.to_string())?;
            let seed_vec = hs
                .read_ik_initial_or_signal_fallback(&pair_init.noise_handshake_msg)
                .map_err(|e| e.to_string())?;
            // IK lets any initiator present any static key: only phones paired by QR (or
            // pinned on first use during migration) may reconnect. No reply on rejection.
            let phone_key = hs
                .remote_static()
                .ok_or_else(|| "IK hello without a static key".to_string())?;
            {
                let mut g = self.inner.lock().expect("runtime mutex");
                match g.trusted_peer_keys.as_mut() {
                    Some(trusted) if !trusted.contains(&phone_key) => {
                        return Err(format!(
                            "rejected IK reconnect from unpaired phone key {}",
                            URL_SAFE_NO_PAD.encode(phone_key)
                        ));
                    }
                    Some(_) => {}
                    None => {
                        g.trusted_peer_keys = Some(BTreeSet::from([phone_key]));
                    }
                }
            }
            if seed_vec.len() != 32 {
                return Err("invalid 32-byte media_seed in IK hello".into());
            }
            let mut seed = [0u8; 32];
            seed.copy_from_slice(&seed_vec);
            let msg2 = hs.write_message(b"ok").map_err(|e| e.to_string())?;
            let done = hs.into_completed(&seed, None).map_err(|e| e.to_string())?;

            let reply = ControlEnvelope {
                seq: 1,
                sent_mono_us: self.mono_us(),
                payload: Some(Payload::PairConfirm(PairConfirm {
                    device_id: local_id.public_fingerprint(),
                    device_name: host_name,
                    noise_handshake_msg: msg2,
                    udp_media_port: udp_port as u32,
                    session_tag: done.media_keys.session_tag as u32,
                    media_tunnel_port: self.tunnel_port_for(observed_transport),
                })),
            };
            stream
                .write_all(&encode_framed_envelope(&reply).map_err(|e| e.to_string())?)
                .map_err(|e| e.to_string())?;
            done
        };

        // Everything after the handshake is sealed with the Noise transport keys.
        let cipher = Arc::new(ControlCipher::new(completed.control_transport));

        // Install stateless AEAD media opener for UDP receiver!
        let opener = StatelessMediaOpener::new(
            MediaCipherSuite::Aes256Gcm,
            &completed.media_keys.android_to_mac_key,
            completed.media_keys.epoch,
            MediaDirection::AndroidToMac,
        );
        {
            let mut rx_guard = shared_rx.lock().expect("rx mutex");
            *rx_guard = Some((
                MediaReassembler::new(
                    completed.media_keys.session_tag,
                    opener,
                    ReassemblerConfig::default(),
                ),
                KalmanClockSynchronizer::default(),
                LowLatencyOpusDecoder::new(1).map_err(|e| e.to_string())?,
            ));
        }
        // Audio frame ids restart with the session; keep buffered audio, drop the old position.
        self.audio_rx.lock().expect("audio rx mutex").recovery.reset();

        if is_xxpsk3_pairing {
            let ack = ControlEnvelope {
                seq: 2,
                sent_mono_us: self.mono_us(),
                payload: Some(Payload::SessionAck(lensbridge_proto::SessionAck {
                    acked_seq: 2,
                    accepted: true,
                    reason: "media_reassembler_ready".to_string(),
                })),
            };
            stream
                .write_all(&seal_envelope(&cipher, &ack)?)
                .map_err(|e| e.to_string())?;
        }

        // Update session state and flush initial StartStream if demand is active!
        let my_gen = {
            let mut g = self.inner.lock().expect("runtime mutex");
            g.active_control_gen = g.active_control_gen.wrapping_add(1);
            let conn_gen = g.active_control_gen;
            g.control_tx_queue.clear();
            g.paired_peer_name = Some(pair_init.device_name);
            g.paired_peer_pub = Some(completed.remote_static_public);
            if is_xxpsk3_pairing {
                g.active_qr_psk = None;
                g.trusted_peer_keys
                    .get_or_insert_with(BTreeSet::new)
                    .insert(completed.remote_static_public);
            }
            g.session.set_paired_device(&pair_init.device_id);
            g.session.set_observed_transport(observed_transport);
            let cmds = g.session.on_handshake_established();
            enqueue_session_commands(&mut g, cmds, self.mono_us());
            conn_gen
        };

        // Wake a superseded connection's writer so it exits and closes its socket.
        {
            let g = self.inner.lock().expect("runtime mutex");
            g.control_tx_cv.notify_all();
        }

        // Writer: flushes control envelopes (Micro-NACKs, PLIs, StartStream...) the moment they
        // are queued. Reads must never delay these: a Micro-NACK is useless once the reassembler
        // gives up on the frame.
        let writer_stream = stream.try_clone().map_err(|e| e.to_string())?;
        let rt_writer = Arc::clone(self);
        let writer_cipher = Arc::clone(&cipher);
        thread::Builder::new()
            .name("lensbridge-ctrl-tx".into())
            .spawn(move || rt_writer.run_control_writer(writer_stream, my_gen, &writer_cipher))
            .map_err(|e| e.to_string())?;

        // Reader: the read timeout bounds how long a superseded or silent connection lingers.
        let _ = stream.set_read_timeout(Some(Duration::from_millis(250)));
        let mut tmp = [0u8; 2048];
        let mut last_rx = Instant::now();
        loop {
            {
                let g = self.inner.lock().expect("runtime mutex");
                if g.active_control_gen != my_gen {
                    break;
                }
            }
            // Android sends telemetry every second and answers every ClockPing; silence means
            // the phone is gone even if TCP never saw a FIN.
            if last_rx.elapsed() >= self.liveness_timeout() {
                break;
            }
            match stream.read(&mut tmp) {
                Ok(0) => break,
                Ok(n) => {
                    last_rx = Instant::now();
                    rx_buf.extend_from_slice(&tmp[..n]);
                    match self.dispatch_sealed(&cipher, &mut rx_buf, |env| {
                        self.handle_inbound_host_envelope(env)
                    }) {
                        Ok(()) => {}
                        Err(e) => {
                            eprintln!("[LensBridge] closing control link: {e}");
                            break;
                        }
                    }
                }
                Err(ref e)
                    if e.kind() == std::io::ErrorKind::WouldBlock
                        || e.kind() == std::io::ErrorKind::TimedOut => {}
                Err(_) => break,
            }
        }
        self.on_control_link_closed(my_gen);
        let _ = stream.shutdown(std::net::Shutdown::Both);
        Ok(())
    }

    /// Sends queued control envelopes for connection `my_gen` until it closes or is superseded.
    /// Opens and handles every complete sealed envelope buffered in `rx_buf`.
    fn dispatch_sealed(
        &self,
        cipher: &ControlCipher,
        rx_buf: &mut BytesMut,
        mut handle: impl FnMut(ControlEnvelope),
    ) -> Result<(), String> {
        while let Some(env) = try_open_envelope(cipher, rx_buf)? {
            handle(env);
        }
        Ok(())
    }

    fn run_control_writer(&self, mut stream: TcpStream, my_gen: u64, cipher: &ControlCipher) {
        let mut g = self.inner.lock().expect("runtime mutex");
        let cv = Arc::clone(&g.control_tx_cv);
        let mut last_ping = Instant::now();
        let mut next_ping_id = 1u64;
        loop {
            if g.active_control_gen != my_gen {
                break;
            }
            // Pings go out on a fixed schedule even while NACKs/PLIs flow: they are both the
            // keepalive and the RTT probe for bitrate control.
            let heartbeat_due =
                last_ping.elapsed() >= self.heartbeat_interval() && !self.heartbeats_suppressed();
            if g.control_tx_queue.is_empty() && !heartbeat_due {
                g = cv
                    .wait_timeout(g, Duration::from_millis(100))
                    .expect("runtime mutex")
                    .0;
                continue;
            }
            let mut batch: Vec<ControlEnvelope> = g.control_tx_queue.drain(..).collect();
            if heartbeat_due {
                // Keepalive: lets Android detect a dead Mac, and its ClockPong carries RTT.
                last_ping = Instant::now();
                let seq = next_seq(&mut g);
                batch.push(ControlEnvelope {
                    seq,
                    sent_mono_us: self.mono_us(),
                    payload: Some(Payload::ClockPing(lensbridge_proto::ClockPing {
                        ping_id: next_ping_id,
                        mac_send_mono_ns: self.mono_ns(),
                    })),
                });
                next_ping_id += 1;
            }
            drop(g);
            let mut failed = false;
            for env in batch {
                let written = seal_envelope(cipher, &env)
                    .and_then(|framed| stream.write_all(&framed).map_err(|e| e.to_string()));
                if written.is_err() {
                    failed = true;
                    break;
                }
            }
            if failed {
                self.on_control_link_closed(my_gen);
                break;
            }
            g = self.inner.lock().expect("runtime mutex");
        }
        // Unblocks the reader so both halves of this connection exit together.
        let _ = stream.shutdown(std::net::Shutdown::Both);
    }

    fn on_control_link_closed(&self, conn_gen: u64) {
        let mut g = self.inner.lock().expect("runtime mutex");
        if g.active_control_gen != conn_gen {
            return;
        }
        g.fps = 0.0;
        g.peer_encoded_fps = 0.0;
        g.video_fps_frame_count = 0;
        let cmds = g.session.on_active_transport_disconnected();
        enqueue_session_commands(&mut g, cmds, self.mono_us());
    }

    fn handle_inbound_host_envelope(&self, env: ControlEnvelope) {
        let Some(payload) = env.payload else {
            return;
        };
        let mut g = self.inner.lock().expect("runtime mutex");
        if let Payload::DeviceTelemetry(t) = payload {
            g.battery_percent = t.battery_percent;
            g.is_charging = t.is_charging;
            g.thermal_status =
                ThermalStatus::try_from(t.thermal_status).unwrap_or(ThermalStatus::None);
            // RTT and loss are measured here (ClockPong, reassembler); the phone cannot see
            // either and always reports 0.
            g.bitrate_kbps = t.bitrate_kbps;
            // Keep the phone's encoder rate separate: it must never mask a Mac that is
            // receiving nothing.
            g.peer_encoded_fps = t.encoded_fps;
            g.stationary_mount_active = t.stationary_mount_active;
            g.active_lens_id = t.active_lens_id;
            g.active_zoom_ratio = t.active_zoom_ratio;
            g.oled_blackout_enabled = t.oled_blackout_active;

            let (thermal, rtt_us, loss_ppm) = (g.thermal_status, g.rtt_us, g.packet_loss_ppm);
            if let Some(cmd) = g.session.on_telemetry_tick(thermal, rtt_us, loss_ppm) {
                enqueue_session_commands(&mut g, vec![cmd], self.mono_us());
            }
        } else if let Payload::CapabilitiesReport(caps) = payload {
            g.peer_lenses = caps.lenses;
        } else if let Payload::ClockPong(pong) = payload {
            let now_ns = self.mono_ns();
            let turnaround = pong
                .android_send_mono_ns
                .saturating_sub(pong.android_recv_mono_ns);
            let rtt_us = (now_ns
                .saturating_sub(pong.mac_send_mono_ns)
                .saturating_sub(turnaround)
                / 1_000)
                .max(1) as u32;
            // RFC 6298-style smoothing (1/8 gain); first sample taken as-is.
            g.rtt_us = if g.rtt_us == 0 {
                rtt_us
            } else {
                ((g.rtt_us as u64 * 7 + rtt_us as u64) / 8) as u32
            };
        }
    }

    /// Android: stores this phone's lens list and sends it to the Mac if connected.
    pub(crate) fn report_android_capabilities(
        &self,
        manufacturer: String,
        model: String,
        android_sdk_int: u32,
        lenses: Vec<crate::api::FfiLensCapability>,
    ) {
        let report = CapabilitiesReport {
            manufacturer,
            model,
            android_sdk_int,
            supports_hevc_hw: true,
            supports_avc_hw: true,
            lenses: lenses
                .into_iter()
                .map(|l| LensCapability {
                    lens_id: l.lens_id,
                    label: l.label,
                    facing: 0,
                    min_zoom_ratio: l.zoom_ratio,
                    max_zoom_ratio: l.zoom_ratio,
                    focal_length_mm: 0.0,
                    is_logical_multi_camera: false,
                    supports_60fps: l.supports_60fps,
                    supports_4k: false,
                    default_zoom_ratio: l.zoom_ratio,
                    is_ultra_wide: l.is_ultra_wide,
                    is_telephoto: l.is_telephoto,
                })
                .collect(),
        };
        let connected = self.sender_media.lock().expect("sender media mutex").is_some();
        let now_us = self.mono_us();
        let mut g = self.inner.lock().expect("runtime mutex");
        g.local_capabilities = Some(report.clone());
        if connected {
            let seq = next_seq(&mut g);
            g.control_tx_queue.push_back(ControlEnvelope {
                seq,
                sent_mono_us: now_us,
                payload: Some(Payload::CapabilitiesReport(report)),
            });
        }
    }

    /// macOS: lenses the connected phone reported.
    pub(crate) fn peer_lens_capabilities(&self) -> Vec<crate::api::FfiLensCapability> {
        let g = self.inner.lock().expect("runtime mutex");
        g.peer_lenses
            .iter()
            .map(|l| {
                let zoom = if l.default_zoom_ratio > 0.0 { l.default_zoom_ratio } else { 1.0 };
                crate::api::FfiLensCapability {
                    lens_id: l.lens_id.clone(),
                    label: l.label.clone(),
                    zoom_ratio: zoom,
                    is_ultra_wide: l.is_ultra_wide,
                    is_telephoto: l.is_telephoto,
                    supports_60fps: l.supports_60fps,
                }
            })
            .collect()
    }

    /// Records the receiver's raw network loss for the last report interval.
    fn record_receiver_loss(&self, loss_ppm: u32) {
        self.inner.lock().expect("runtime mutex").packet_loss_ppm = loss_ppm;
    }

    fn handle_reassembly_step(
        &self,
        step: lensbridge_transport::reassembly::ReassemblyStep,
        clk: &mut KalmanClockSynchronizer,
        opus_dec: &mut LowLatencyOpusDecoder,
        now_us: u64,
        now_ns: u64,
    ) {
        if !step.actions.is_empty() {
            let mut g = self.inner.lock().expect("runtime mutex");
            for action in step.actions {
                let seq = next_seq(&mut g);
                let payload = match action {
                    RecoveryAction::SendMicroNack {
                        frame_id,
                        missing_packet_seqs,
                    } => Payload::MicroNack(lensbridge_proto::MicroNack {
                        frame_id,
                        missing_packet_seqs,
                    }),
                    RecoveryAction::SendPli {
                        last_good_frame_id,
                        reason,
                    } => Payload::RequestKeyframe(RequestKeyframe {
                        last_good_frame_id,
                        reason: reason.to_string(),
                    }),
                };
                push_control(
                    &mut g,
                    ControlEnvelope {
                        seq,
                        sent_mono_us: now_us,
                        payload: Some(payload),
                    },
                );
            }
        }

        for frame in step.frames {
            let mapped_ns = map_frame_pts_to_mac_ns(clk, &frame, now_ns);
            match frame.stream_id {
                StreamId::Video => {
                    if let Ok(unpacked) = unpack_video_access_unit(&frame.payload) {
                        if !unpacked.length_prefixed_nals.is_empty() {
                            self.record_video_frame_for_fps();
                        }
                        dispatch_video_frame_to_native_sink(
                            frame.codec,
                            frame.frame_id,
                            mapped_ns,
                            frame.rotation,
                            frame.mirror_horizontal,
                            &unpacked,
                        );
                    }
                }
                StreamId::Audio => {
                    // Played out by `run_audio_playout_clock` at the Mac's own pace.
                    let mut audio = self.audio_rx.lock().expect("audio rx mutex");
                    let now = Instant::now();
                    for pcm in audio.recovery.decode(opus_dec, frame.frame_id, &frame.payload) {
                        audio.playout.push(&pcm, now);
                        audio.blocks_received += 1;
                    }
                }
            }
        }
    }

    pub(crate) fn create_qr_ticket(
        &self,
        candidate_ips: Vec<String>,
    ) -> Result<FfiQrPairingTicket, String> {
        let now_sec = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs();
        let expires_sec = now_sec + 300; // 5-minute QR expiry

        let mut g = self.inner.lock().expect("runtime mutex");
        let ips = if candidate_ips.is_empty() {
            vec!["127.0.0.1".to_string()]
        } else {
            candidate_ips
        };
        let (qr, psk) = QrPairingPayload::new_random_psk(
            g.device_name.clone(),
            g.identity.public_key(),
            g.control_port,
            ips,
            LENSBRIDGE_BLE_SERVICE_UUID,
            expires_sec,
        );
        let qr_uri = qr.to_qr_uri().map_err(|e| e.to_string())?;
        g.active_qr_psk = Some(psk);

        Ok(FfiQrPairingTicket {
            qr_uri,
            host_fingerprint: g.identity.public_fingerprint(),
            control_port: g.control_port,
            expires_unix_sec: expires_sec,
        })
    }

    pub(crate) fn pair_android_from_qr(
        self: &Arc<Self>,
        qr_uri: String,
        android_device_name: String,
    ) -> Result<crate::api::FfiPairingResult, String> {
        let now_sec = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs();
        let qr = QrPairingPayload::from_qr_uri(&qr_uri, now_sec).map_err(|e| e.to_string())?;
        let host_pub = qr.decode_host_public_key().map_err(|e| e.to_string())?;
        let psk = qr.decode_psk().map_err(|e| e.to_string())?;
        if qr.candidate_ips.is_empty() {
            return Err("QR ticket contained no host IP candidates".to_string());
        }

        // Prioritize routable LAN IPv4 addresses over link-local (169.254.x.x) and loopback.
        let mut ordered_ips: Vec<&String> = qr.candidate_ips.iter().collect();
        ordered_ips.sort_by_key(|ip| {
            if ip.starts_with("127.") {
                2u8
            } else if ip.starts_with("169.254.") {
                1u8
            } else {
                0u8
            }
        });

        let mut connected: Option<(SocketAddr, TcpStream)> = None;
        let mut last_err = String::new();
        for target_ip in ordered_ips {
            let addr: SocketAddr = match format!("{target_ip}:{}", qr.control_port).parse() {
                Ok(a) => a,
                Err(e) => {
                    last_err = e.to_string();
                    continue;
                }
            };
            match TcpStream::connect_timeout(&addr, Duration::from_secs(2)) {
                Ok(s) => {
                    connected = Some((addr, s));
                    break;
                }
                Err(e) => {
                    last_err = format!("{addr}: {e}");
                }
            }
        }
        let (addr, mut stream) = connected
            .ok_or_else(|| format!("failed to connect to macOS host ({last_err})"))?;
        let _ = stream.set_nodelay(true);
        let _ = stream.set_read_timeout(Some(Duration::from_secs(5)));
        let _ = stream.set_write_timeout(Some(Duration::from_secs(5)));

        let local_id = {
            let mut g = self.inner.lock().expect("runtime mutex");
            g.device_name = android_device_name.clone();
            g.identity.clone()
        };

        let mut hs = NoiseControlHandshake::new_pairing_initiator(&local_id, &psk)
            .map_err(|e| e.to_string())?;
        let msg1 = hs.write_message(b"").map_err(|e| e.to_string())?;
        let init_env = ControlEnvelope {
            seq: 1,
            sent_mono_us: self.mono_us(),
            payload: Some(Payload::PairInit(PairInit {
                device_id: local_id.public_fingerprint(),
                device_name: android_device_name,
                noise_handshake_msg: msg1,
                protocol_version: CONTROL_PROTOCOL_VERSION,
            })),
        };
        stream
            .write_all(&encode_framed_envelope(&init_env).map_err(|e| e.to_string())?)
            .map_err(|e| e.to_string())?;

        let mut rx_buf = BytesMut::with_capacity(4096);
        let resp_env = read_next_envelope(&mut stream, &mut rx_buf)?;
        let Payload::PairConfirm(confirm) = resp_env
            .payload
            .ok_or_else(|| "empty PairConfirm".to_string())?
        else {
            return Err("expected PairConfirm from macOS host".into());
        };
        hs.read_message(&confirm.noise_handshake_msg)
            .map_err(|e| e.to_string())?;

        let media_seed = generate_media_seed();
        let msg3 = hs.write_message(&media_seed).map_err(|e| e.to_string())?;
        let fin_env = ControlEnvelope {
            seq: 2,
            sent_mono_us: self.mono_us(),
            payload: Some(Payload::PairInit(PairInit {
                device_id: local_id.public_fingerprint(),
                device_name: String::new(),
                noise_handshake_msg: msg3,
                protocol_version: CONTROL_PROTOCOL_VERSION,
            })),
        };
        stream
            .write_all(&encode_framed_envelope(&fin_env).map_err(|e| e.to_string())?)
            .map_err(|e| e.to_string())?;

        let completed = hs
            .into_completed(&media_seed, Some(&host_pub))
            .map_err(|e| e.to_string())?;
        let cipher = Arc::new(ControlCipher::new(completed.control_transport));

        // Wait for macOS host SessionAck (sealed) confirming UDP MediaReassembler is armed!
        let ack_env = read_next_sealed_envelope(&mut stream, &mut rx_buf, &cipher)?;
        match ack_env.payload {
            Some(Payload::SessionAck(ack)) if ack.accepted => {}
            _ => return Err("macOS host rejected pairing SessionAck".into()),
        }

        self.install_android_sender_session(
            stream,
            rx_buf,
            SocketAddr::new(addr.ip(), confirm.udp_media_port as u16),
            confirm.media_tunnel_port as u16,
            completed.media_keys,
            completed.remote_static_public,
            cipher,
            qr.host_name.clone(),
        )?;

        Ok(crate::api::FfiPairingResult {
            host_public_key_b64: URL_SAFE_NO_PAD.encode(host_pub),
            host_fingerprint: lensbridge_crypto::public_key_fingerprint(&host_pub),
            host_ip: addr.ip().to_string(),
            control_port: addr.port(),
            host_name: confirm.device_name.clone(),
        })
    }

    pub(crate) fn connect_paired_host(
        self: &Arc<Self>,
        host_ip: String,
        control_port: u16,
        host_pub_b64: String,
        android_device_name: String,
    ) -> Result<String, String> {
        let host_pub = decode_exact_32(&host_pub_b64).map_err(|e| e.to_string())?;
        let addr: SocketAddr = format!("{host_ip}:{control_port}")
            .parse()
            .map_err(|e: std::net::AddrParseError| e.to_string())?;

        // Prefer the cable: with USB debugging on, the Mac installs `adb reverse` so it is
        // reachable at loopback on the same port. Without it the connect is refused at once.
        let usb = SocketAddr::new(IpAddr::from([127, 0, 0, 1]), control_port);
        if usb != addr {
            if let Ok(name) = self.ik_reconnect_to(usb, &host_pub, &android_device_name) {
                return Ok(name);
            }
        }
        let first_err = match self.ik_reconnect_to(addr, &host_pub, &android_device_name) {
            Ok(name) => return Ok(name),
            Err(e) => e,
        };
        if !self.mdns_reconnect_fallback.load(Ordering::Relaxed) {
            return Err(first_err);
        }
        // DHCP may have moved the Mac since pairing. Find it on the LAN by the fingerprint of
        // the pinned key; the IK handshake below still proves it holds that key.
        let records = MdnsDiscoveryAgent::new()
            .and_then(|agent| {
                let found = agent.browse(MDNS_RECONNECT_BROWSE);
                agent.shutdown();
                found
            })
            .unwrap_or_default();
        let fingerprint = lensbridge_crypto::public_key_fingerprint(&host_pub);
        for alt in mdns_addresses_for_host(&records, &fingerprint, addr) {
            if let Ok(name) = self.ik_reconnect_to(alt, &host_pub, &android_device_name) {
                return Ok(name);
            }
        }
        Err(first_err)
    }

    /// One Noise_IK reconnect attempt to the paired Mac at `addr`.
    fn ik_reconnect_to(
        self: &Arc<Self>,
        addr: SocketAddr,
        host_pub: &[u8; 32],
        android_device_name: &str,
    ) -> Result<String, String> {
        let android_device_name = android_device_name.to_string();
        let host_pub = *host_pub;
        let mut stream = TcpStream::connect_timeout(&addr, Duration::from_secs(3))
            .map_err(|e| format!("failed to connect to paired host {addr}: {e}"))?;
        let _ = stream.set_nodelay(true);
        let _ = stream.set_read_timeout(Some(Duration::from_secs(5)));
        let _ = stream.set_write_timeout(Some(Duration::from_secs(5)));

        let local_id = {
            let mut g = self.inner.lock().expect("runtime mutex");
            g.device_name = android_device_name.clone();
            g.identity.clone()
        };

        let media_seed = generate_media_seed();
        let mut hs = NoiseControlHandshake::new_ik_initiator(&local_id, &host_pub)
            .map_err(|e| e.to_string())?;
        let msg1 = hs.write_message(&media_seed).map_err(|e| e.to_string())?;
        let init_env = ControlEnvelope {
            seq: 1,
            sent_mono_us: self.mono_us(),
            payload: Some(Payload::PairInit(PairInit {
                device_id: local_id.public_fingerprint(),
                device_name: android_device_name,
                noise_handshake_msg: msg1,
                protocol_version: CONTROL_PROTOCOL_VERSION,
            })),
        };
        stream
            .write_all(&encode_framed_envelope(&init_env).map_err(|e| e.to_string())?)
            .map_err(|e| e.to_string())?;

        let mut rx_buf = BytesMut::with_capacity(4096);
        let resp_env = read_next_envelope(&mut stream, &mut rx_buf)?;
        let Payload::PairConfirm(confirm) = resp_env
            .payload
            .ok_or_else(|| "empty PairConfirm".to_string())?
        else {
            return Err("expected PairConfirm on IK reconnect".into());
        };
        hs.read_message(&confirm.noise_handshake_msg)
            .map_err(|e| e.to_string())?;

        let completed = hs
            .into_completed(&media_seed, Some(&host_pub))
            .map_err(|e| e.to_string())?;
        let host_name = confirm.device_name.clone();
        let cipher = Arc::new(ControlCipher::new(completed.control_transport));

        self.install_android_sender_session(
            stream,
            rx_buf,
            SocketAddr::new(addr.ip(), confirm.udp_media_port as u16),
            confirm.media_tunnel_port as u16,
            completed.media_keys,
            completed.remote_static_public,
            cipher,
            host_name.clone(),
        )?;

        Ok(host_name)
    }

    fn install_android_sender_session(
        self: &Arc<Self>,
        mut stream: TcpStream,
        mut rx_buf: BytesMut,
        peer_udp_addr: SocketAddr,
        media_tunnel_port: u16,
        media_keys: lensbridge_crypto::DirectionalMediaKeys,
        host_static_public: [u8; 32],
        cipher: Arc<ControlCipher>,
        host_name: String,
    ) -> Result<(), String> {
        let tunnel = if media_tunnel_port != 0 && peer_udp_addr.ip().is_loopback() {
            let tunnel_addr = SocketAddr::new(peer_udp_addr.ip(), media_tunnel_port);
            TcpStream::connect_timeout(&tunnel_addr, Duration::from_secs(1))
                .ok()
                .map(|stream| {
                    let _ = stream.set_nodelay(true);
                    // A stalled cable must not wedge the encoder thread for long.
                    let _ = stream.set_write_timeout(Some(Duration::from_millis(500)));
                    stream
                })
        } else {
            None
        };
        let link = match tunnel {
            Some(stream) => MediaLink::Tunnel(Arc::new(Mutex::new(stream))),
            None => {
                let udp_socket = UdpSocket::bind("0.0.0.0:0").map_err(|e| e.to_string())?;
                let _ = configure_low_latency_udp_socket(&udp_socket);
                MediaLink::Udp {
                    socket: Arc::new(udp_socket),
                    peer: peer_udp_addr,
                }
            }
        };

        let sealer = StatelessMediaSealer::new(
            MediaCipherSuite::Aes256Gcm,
            &media_keys.android_to_mac_key,
            media_keys.epoch,
            MediaDirection::AndroidToMac,
        );
        let opus_encoder = LowLatencyOpusEncoder::new(1, 64_000).map_err(|e| e.to_string())?;

        {
            let mut sm = self.sender_media.lock().expect("sender media mutex");
            *sm = Some(ActiveSenderMedia {
                link,
                hevc_converter: BitstreamConverter::new(WireCodecId::Hevc),
                avc_converter: BitstreamConverter::new(WireCodecId::Avc),
                opus_encoder,
                audio_staging_f32: Vec::with_capacity(OPUS_FRAME_SAMPLES_PER_CH * 2),
                packetizer: MediaPacketizer::new(media_keys.session_tag, sealer),
                enable_xor_fec: true,
            });
        }

        let observed_transport = if peer_udp_addr.ip().is_loopback() {
            TransportKind::UsbAdb
        } else {
            TransportKind::Wifi5ghz
        };

        let my_gen = {
            let mut g = self.inner.lock().expect("runtime mutex");
            g.active_control_gen = g.active_control_gen.wrapping_add(1);
            let conn_gen = g.active_control_gen;
            g.paired_peer_name = Some(host_name.clone());
            g.paired_peer_pub = Some(host_static_public);
            g.control_tx_queue.clear();
            if let Some(caps) = g.local_capabilities.clone() {
                let seq = next_seq(&mut g);
                g.control_tx_queue.push_back(ControlEnvelope {
                    seq,
                    sent_mono_us: self.mono_us(),
                    payload: Some(Payload::CapabilitiesReport(caps)),
                });
            }
            g.session.on_client_connected(host_name, observed_transport);
            conn_gen
        };

        // Spawn Android control reader + periodic DeviceTelemetry keepalive thread. The short
        // read timeout bounds how long a queued envelope waits to be sent.
        let rt_clone = Arc::clone(self);
        let _ = stream.set_read_timeout(Some(Duration::from_millis(20)));
        thread::Builder::new()
            .name("lensbridge-phone-ctrl".into())
            .spawn(move || {
                // Drain any sealed envelopes (e.g. StartStream) coalesced into the TCP read
                // buffer alongside PairConfirm / SessionAck during the handshake.
                let mut link_ok = rt_clone
                    .dispatch_sealed(&cipher, &mut rx_buf, |env| {
                        rt_clone.handle_inbound_android_command(env)
                    })
                    .is_ok();
                let mut tmp = [0u8; 2048];
                let mut last_telemetry = Instant::now();
                let mut last_rx = Instant::now();
                while link_ok {
                    {
                        let g = rt_clone.inner.lock().expect("runtime mutex");
                        if g.active_control_gen != my_gen {
                            return;
                        }
                    }
                    // The Mac pings after every idle second. Silence means it quit, slept or
                    // lost Wi-Fi: stop streaming instead of blasting UDP at nobody.
                    if last_rx.elapsed() >= rt_clone.liveness_timeout() {
                        break;
                    }

                    // Send whatever the phone queued for the Mac (e.g. CapabilitiesReport).
                    let queued: Vec<ControlEnvelope> = {
                        let mut g = rt_clone.inner.lock().expect("runtime mutex");
                        g.control_tx_queue.drain(..).collect()
                    };
                    let mut queued_ok = true;
                    for env in &queued {
                        let written = seal_envelope(&cipher, env).and_then(|framed| {
                            stream.write_all(&framed).map_err(|e| e.to_string())
                        });
                        if written.is_err() {
                            queued_ok = false;
                            break;
                        }
                    }
                    if !queued_ok {
                        break;
                    }

                    if last_telemetry.elapsed() >= rt_clone.heartbeat_interval()
                        && !rt_clone.heartbeats_suppressed()
                    {
                        last_telemetry = Instant::now();
                        let env = rt_clone.build_android_telemetry_envelope();
                        let written = seal_envelope(&cipher, &env).and_then(|framed| {
                            stream.write_all(&framed).map_err(|e| e.to_string())
                        });
                        if written.is_err() {
                            break;
                        }
                    }

                    match stream.read(&mut tmp) {
                        Ok(0) => break,
                        Ok(n) => {
                            last_rx = Instant::now();
                            rx_buf.extend_from_slice(&tmp[..n]);
                            let mut pongs = Vec::new();
                            let opened = rt_clone.dispatch_sealed(&cipher, &mut rx_buf, |env| {
                                match env.payload {
                                    Some(Payload::ClockPing(ping)) => {
                                        if !rt_clone.heartbeats_suppressed() {
                                            pongs.push(rt_clone.build_clock_pong(ping, last_rx));
                                        }
                                    }
                                    _ => rt_clone.handle_inbound_android_command(env),
                                }
                            });
                            if let Err(e) = opened {
                                eprintln!("[LensBridge] closing control link: {e}");
                                link_ok = false;
                            }
                            for pong in pongs {
                                let written = seal_envelope(&cipher, &pong).and_then(|framed| {
                                    stream.write_all(&framed).map_err(|e| e.to_string())
                                });
                                if written.is_err() {
                                    link_ok = false;
                                    break;
                                }
                            }
                        }
                        Err(ref e)
                            if e.kind() == std::io::ErrorKind::WouldBlock
                                || e.kind() == std::io::ErrorKind::TimedOut => {}
                        Err(_) => break,
                    }
                }
                rt_clone.on_android_control_disconnected(my_gen);
            })
            .map_err(|e| e.to_string())?;

        Ok(())
    }

    /// Answers a Mac `ClockPing` with Android-side receive/send times (`received_at` is when
    /// the bytes were read).
    fn build_clock_pong(&self, ping: lensbridge_proto::ClockPing, received_at: Instant) -> ControlEnvelope {
        let recv_ns = received_at.saturating_duration_since(self.started_at).as_nanos() as u64;
        let mut g = self.inner.lock().expect("runtime mutex");
        let seq = next_seq(&mut g);
        ControlEnvelope {
            seq,
            sent_mono_us: self.mono_us(),
            payload: Some(Payload::ClockPong(lensbridge_proto::ClockPong {
                ping_id: ping.ping_id,
                mac_send_mono_ns: ping.mac_send_mono_ns,
                android_recv_mono_ns: recv_ns,
                android_send_mono_ns: self.mono_ns(),
            })),
        }
    }

    fn build_android_telemetry_envelope(&self) -> ControlEnvelope {
        let now_us = self.mono_us();
        let mut g = self.inner.lock().expect("runtime mutex");
        let seq = next_seq(&mut g);
        ControlEnvelope {
            seq,
            sent_mono_us: now_us,
            payload: Some(Payload::DeviceTelemetry(lensbridge_proto::DeviceTelemetry {
                active_transport: g.session.active_transport() as i32,
                battery_percent: g.battery_percent,
                is_charging: g.is_charging,
                thermal_status: g.thermal_status as i32,
                rtt_us: g.rtt_us,
                packet_loss_ppm: g.packet_loss_ppm,
                bitrate_kbps: g.bitrate_kbps,
                encoded_fps: g.fps,
                stationary_mount_active: g.stationary_mount_active,
                active_lens_id: g.active_lens_id.clone(),
                active_zoom_ratio: g.active_zoom_ratio,
                oled_blackout_active: g.oled_blackout_enabled,
            })),
        }
    }

    fn on_android_control_disconnected(&self, conn_gen: u64) {
        let should_cleanup = {
            let mut g = self.inner.lock().expect("runtime mutex");
            if g.active_control_gen != conn_gen {
                return;
            }
            let was_streaming = matches!(
                g.session.phase(),
                SessionPhase::StreamingUsb | SessionPhase::StreamingWifi
            );
            g.session.on_client_disconnected();
            g.fps = 0.0;
            g.peer_encoded_fps = 0.0;
            g.video_fps_frame_count = 0;
            if was_streaming {
                g.android_hw_commands
                    .push_back(FfiAndroidHardwareCommand {
                        command_type: "stop_stream".to_string(),
                        width: 0,
                        height: 0,
                        fps: 0,
                        bitrate_kbps: 0,
                        use_hevc: true,
                        lens_id: String::new(),
                        zoom_ratio: 1.0,
                        ev_offset: 0.0,
                        flag_enabled: true,
                    });
            }
            true
        };
        if should_cleanup {
            let mut sm = self.sender_media.lock().expect("sender media mutex");
            *sm = None;
        }
    }

    /// Android: ends the session with the Mac because the capture UI is going away. Stops the
    /// UDP sender, returns to idle, and makes the control thread exit and close its socket so
    /// the Mac sees the disconnect at once instead of after a liveness timeout.
    #[cfg_attr(not(target_os = "android"), allow(dead_code))] // called from jni_media (Android)
    pub(crate) fn disconnect_peer(&self) {
        let conn_gen = self.inner.lock().expect("runtime mutex").active_control_gen;
        self.on_android_control_disconnected(conn_gen);
        let mut g = self.inner.lock().expect("runtime mutex");
        if g.active_control_gen == conn_gen {
            g.active_control_gen = g.active_control_gen.wrapping_add(1);
        }
    }

    /// macOS: replaces the phone keys allowed to reconnect with `Noise_IK` (base64url).
    pub(crate) fn set_trusted_peer_keys(&self, keys_b64: Vec<String>) -> Result<(), String> {
        let mut set = BTreeSet::new();
        for k in keys_b64 {
            set.insert(decode_exact_32(&k).map_err(|e| e.to_string())?);
        }
        self.inner.lock().expect("runtime mutex").trusted_peer_keys = Some(set);
        Ok(())
    }

    /// macOS: current trusted phone keys (base64url), or `None` if never configured.
    pub(crate) fn trusted_peer_keys(&self) -> Option<Vec<String>> {
        let g = self.inner.lock().expect("runtime mutex");
        g.trusted_peer_keys
            .as_ref()
            .map(|s| s.iter().map(|k| URL_SAFE_NO_PAD.encode(k)).collect())
    }

    fn record_video_frame_for_fps(&self) {
        let mut g = self.inner.lock().expect("runtime mutex");
        g.video_fps_frame_count = g.video_fps_frame_count.saturating_add(1);
        g.last_video_frame_at = Some(Instant::now());
        let elapsed = g.video_fps_window_start.elapsed();
        if elapsed >= Duration::from_millis(500) {
            let secs = elapsed.as_secs_f32().max(0.001);
            g.fps = (g.video_fps_frame_count as f32) / secs;
            g.video_fps_frame_count = 0;
            g.video_fps_window_start = Instant::now();
        }
    }

    fn handle_inbound_android_command(&self, env: ControlEnvelope) {
        let Some(payload) = env.payload else {
            return;
        };
        match payload {
            Payload::MicroNack(nack) => {
                let retransmit = {
                    let sm = self.sender_media.lock().expect("sender media mutex");
                    sm.as_ref().map(|active| {
                        (
                            active.link.clone(),
                            active.packetizer.lookup_retransmits(&nack.missing_packet_seqs),
                        )
                    })
                };
                if let Some((link, pkts)) = retransmit {
                    for pkt in pkts {
                        link.send(&pkt);
                    }
                }
            }
            Payload::StartStream(s) => {
                let spec = s.video.unwrap_or(VideoFormatSpec {
                    width: 1920,
                    height: 1080,
                    fps: 60,
                    target_bitrate_kbps: 10_000,
                    codec: 1,
                    low_latency_fec: true,
                });
                let mut g = self.inner.lock().expect("runtime mutex");
                g.session
                    .on_client_stream_started(spec.width, spec.height, spec.fps);
                g.bitrate_kbps = spec.target_bitrate_kbps;
                g.active_lens_id = s.preferred_lens_id.clone();
                g.active_zoom_ratio = s.zoom_ratio.max(0.5);
                g.oled_blackout_enabled = s.oled_blackout;
                let ev = g.exposure_ev;
                g.android_hw_commands
                    .push_back(FfiAndroidHardwareCommand {
                        command_type: "start_stream".to_string(),
                        width: spec.width,
                        height: spec.height,
                        fps: spec.fps,
                        bitrate_kbps: spec.target_bitrate_kbps,
                        use_hevc: spec.codec == 1,
                        lens_id: s.preferred_lens_id,
                        zoom_ratio: s.zoom_ratio.max(0.5),
                        ev_offset: ev,
                        flag_enabled: s.enable_audio,
                    });
            }
            Payload::StopStream(s) => {
                let mut g = self.inner.lock().expect("runtime mutex");
                g.session.on_client_stream_stopped();
                g.fps = 0.0;
                g.peer_encoded_fps = 0.0;
                g.video_fps_frame_count = 0;
                g.android_hw_commands
                    .push_back(FfiAndroidHardwareCommand {
                        command_type: "stop_stream".to_string(),
                        width: 0,
                        height: 0,
                        fps: 0,
                        bitrate_kbps: 0,
                        use_hevc: true,
                        lens_id: String::new(),
                        zoom_ratio: 1.0,
                        ev_offset: 0.0,
                        flag_enabled: s.enter_armed_standby,
                    });
            }
            Payload::UpdateStreamFormat(u) => {
                if let Some(spec) = u.video {
                    let mut g = self.inner.lock().expect("runtime mutex");
                    g.session
                        .on_client_format_updated(spec.width, spec.height, spec.fps);
                    g.bitrate_kbps = spec.target_bitrate_kbps;
                    let lens = g.active_lens_id.clone();
                    let zoom = g.active_zoom_ratio;
                    let ev = g.exposure_ev;
                    g.android_hw_commands
                        .push_back(FfiAndroidHardwareCommand {
                            command_type: "update_format".to_string(),
                            width: spec.width,
                            height: spec.height,
                            fps: spec.fps,
                            bitrate_kbps: spec.target_bitrate_kbps,
                            use_hevc: spec.codec == 1,
                            lens_id: lens,
                            zoom_ratio: zoom,
                            ev_offset: ev,
                            flag_enabled: spec.low_latency_fec,
                        });
                }
            }
            Payload::RequestKeyframe(_) => {
                let mut g = self.inner.lock().expect("runtime mutex");
                g.android_hw_commands
                    .push_back(FfiAndroidHardwareCommand {
                        command_type: "request_keyframe".to_string(),
                        width: 0,
                        height: 0,
                        fps: 0,
                        bitrate_kbps: 0,
                        use_hevc: true,
                        lens_id: String::new(),
                        zoom_ratio: 1.0,
                        ev_offset: 0.0,
                        flag_enabled: true,
                    });
            }
            Payload::SetLens(l) => {
                let mut g = self.inner.lock().expect("runtime mutex");
                g.active_lens_id = l.lens_id.clone();
                g.active_zoom_ratio = l.default_zoom_ratio.max(0.5);
                g.android_hw_commands
                    .push_back(FfiAndroidHardwareCommand {
                        command_type: "set_lens".to_string(),
                        width: 0,
                        height: 0,
                        fps: 0,
                        bitrate_kbps: 0,
                        use_hevc: true,
                        lens_id: l.lens_id,
                        zoom_ratio: l.default_zoom_ratio.max(0.5),
                        ev_offset: 0.0,
                        flag_enabled: true,
                    });
            }
            Payload::SetZoomRatio(z) => {
                let mut g = self.inner.lock().expect("runtime mutex");
                g.active_zoom_ratio = z.zoom_ratio.max(0.5);
                let lens = g.active_lens_id.clone();
                g.android_hw_commands
                    .push_back(FfiAndroidHardwareCommand {
                        command_type: "set_zoom".to_string(),
                        width: 0,
                        height: 0,
                        fps: 0,
                        bitrate_kbps: 0,
                        use_hevc: true,
                        lens_id: lens,
                        zoom_ratio: z.zoom_ratio.max(0.5),
                        ev_offset: 0.0,
                        flag_enabled: z.smooth_ramp,
                    });
            }
            Payload::SetExposureCompensation(e) => {
                let mut g = self.inner.lock().expect("runtime mutex");
                g.exposure_ev = e.ev_offset;
                g.android_hw_commands
                    .push_back(FfiAndroidHardwareCommand {
                        command_type: "set_exposure".to_string(),
                        width: 0,
                        height: 0,
                        fps: 0,
                        bitrate_kbps: 0,
                        use_hevc: true,
                        lens_id: String::new(),
                        zoom_ratio: 1.0,
                        ev_offset: e.ev_offset,
                        flag_enabled: true,
                    });
            }
            Payload::ToggleTorch(t) => {
                let mut g = self.inner.lock().expect("runtime mutex");
                g.torch_enabled = t.enabled;
                g.android_hw_commands
                    .push_back(FfiAndroidHardwareCommand {
                        command_type: "toggle_torch".to_string(),
                        width: 0,
                        height: 0,
                        fps: 0,
                        bitrate_kbps: 0,
                        use_hevc: true,
                        lens_id: String::new(),
                        zoom_ratio: 1.0,
                        ev_offset: 0.0,
                        flag_enabled: t.enabled,
                    });
            }
            Payload::SetOledBlackout(b) => {
                let mut g = self.inner.lock().expect("runtime mutex");
                g.oled_blackout_enabled = b.enabled;
                g.android_hw_commands
                    .push_back(FfiAndroidHardwareCommand {
                        command_type: "set_oled_blackout".to_string(),
                        width: 0,
                        height: 0,
                        fps: 0,
                        bitrate_kbps: 0,
                        use_hevc: true,
                        lens_id: String::new(),
                        zoom_ratio: 1.0,
                        ev_offset: 0.0,
                        flag_enabled: b.enabled,
                    });
            }
            _ => {}
        }
    }

    #[allow(dead_code)]
    pub(crate) fn push_android_encoded_video(
        &self,
        annex_b: &[u8],
        capture_pts_us: u64,
        is_config_flag: bool,
        codec_is_hevc: bool,
        rotation_quadrant: u8,
        mirror_horizontal: bool,
    ) -> Result<usize, String> {
        let mut sm = self.sender_media.lock().expect("sender media mutex");
        let Some(ref mut active) = *sm else {
            return Ok(0);
        };

        let codec = if codec_is_hevc {
            WireCodecId::Hevc
        } else {
            WireCodecId::Avc
        };
        let (conv_meta, wire_slice) = {
            let conv = if codec_is_hevc {
                &mut active.hevc_converter
            } else {
                &mut active.avc_converter
            };
            let (m, s) = conv.convert_annex_b(annex_b).map_err(|e| e.to_string())?;
            (m, s.to_vec())
        };
        // A partial config buffer (e.g. H.264 csd-0 with SPS but no PPS yet) is only cached by
        // the converter; its wire form is the bare flags byte. Sending it would waste a frame_id.
        if wire_slice.len() <= 1 {
            return Ok(0);
        }

        let (_fid, datagrams) = active
            .packetizer
            .packetize_frame(
                OutboundFrameMeta {
                    stream_id: StreamId::Video,
                    codec,
                    capture_pts_us,
                    is_idr: conv_meta.is_idr,
                    is_config: is_config_flag || conv_meta.is_config_only,
                    rotation: RotationQuadrant::from_u8(rotation_quadrant),
                    mirror_horizontal,
                    clock_discontinuity: false,
                    enable_xor_fec: active.enable_xor_fec,
                },
                &wire_slice,
            )
            .map_err(|e| e.to_string())?;

        let is_video_frame = !(is_config_flag || conv_meta.is_config_only);
        let count = datagrams.len();
        // Pace without the lock: a keyframe's datagrams are spread over milliseconds, and
        // audio frames and Micro-NACK retransmits must not wait behind it.
        let link = active.link.clone();
        drop(sm);
        let mut prev_offset_us = 0u32;
        for dgram in datagrams {
            let delta_us = dgram.send_offset_us.saturating_sub(prev_offset_us);
            if delta_us >= 250 {
                thread::sleep(Duration::from_micros(delta_us as u64));
                prev_offset_us = dgram.send_offset_us;
            }
            link.send(&dgram.bytes);
        }
        if is_video_frame {
            self.record_video_frame_for_fps();
        }
        Ok(count)
    }

    #[allow(dead_code)]
    pub(crate) fn push_android_audio_f32(
        &self,
        pcm_f32: &[f32],
        capture_pts_us: u64,
    ) -> Result<(), String> {
        let mut sm = self.sender_media.lock().expect("sender media mutex");
        let Some(ref mut active) = *sm else {
            return Ok(());
        };
        active.audio_staging_f32.extend_from_slice(pcm_f32);
        while active.audio_staging_f32.len() >= OPUS_FRAME_SAMPLES_PER_CH {
            let frame_pcm: Vec<f32> = active
                .audio_staging_f32
                .drain(0..OPUS_FRAME_SAMPLES_PER_CH)
                .collect();
            let opus_bytes = active
                .opus_encoder
                .encode_20ms_f32(&frame_pcm)
                .map_err(|e| e.to_string())?;
            let (_afid, dgrams) = active
                .packetizer
                .packetize_frame(
                    OutboundFrameMeta {
                        stream_id: StreamId::Audio,
                        codec: WireCodecId::Opus,
                        capture_pts_us,
                        is_idr: true,
                        is_config: false,
                        rotation: RotationQuadrant::Deg0,
                        mirror_horizontal: false,
                        clock_discontinuity: false,
                        enable_xor_fec: false,
                    },
                    &opus_bytes,
                )
                .map_err(|e| e.to_string())?;
            for d in dgrams {
                active.link.send(&d.bytes);
            }
        }
        Ok(())
    }

    pub(crate) fn update_cmio_dal_demand(
        &self,
        active_client_count: u32,
        requested_width: u32,
        requested_height: u32,
        requested_fps: u32,
    ) {
        let now_us = self.mono_us();
        let mut g = self.inner.lock().expect("runtime mutex");
        let mut demand = g.session.demand();
        demand.cmio_client_count = active_client_count;
        if requested_width > 0 && requested_height > 0 {
            demand.requested_width = requested_width;
            demand.requested_height = requested_height;
        }
        if requested_fps > 0 {
            demand.requested_fps = requested_fps;
        }
        let cmds = g.session.on_demand_changed(demand);
        enqueue_session_commands(&mut g, cmds, now_us);
    }

    pub(crate) fn set_companion_preview_open(&self, is_open: bool) {
        let now_us = self.mono_us();
        let mut g = self.inner.lock().expect("runtime mutex");
        let mut demand = g.session.demand();
        demand.companion_preview_open = is_open;
        let cmds = g.session.on_demand_changed(demand);
        enqueue_session_commands(&mut g, cmds, now_us);
    }

    pub(crate) fn enqueue_camera_control(&self, payload: Payload) {
        let now_us = self.mono_us();
        let mut g = self.inner.lock().expect("runtime mutex");
        match &payload {
            Payload::SetLens(l) => {
                g.active_lens_id = l.lens_id.clone();
                g.active_zoom_ratio = l.default_zoom_ratio;
            }
            Payload::SetZoomRatio(z) => g.active_zoom_ratio = z.zoom_ratio,
            Payload::SetExposureCompensation(e) => g.exposure_ev = e.ev_offset,
            Payload::ToggleTorch(t) => g.torch_enabled = t.enabled,
            Payload::SetDeskView(d) => g.desk_view_enabled = d.enabled,
            Payload::SetOledBlackout(b) => g.oled_blackout_enabled = b.enabled,
            _ => {}
        }
        // On Android these calls only mirror the phone's own camera state, which reaches the
        // Mac in DeviceTelemetry; queuing them too would grow the queue forever.
        if !self.listeners_running.load(Ordering::Relaxed) {
            return;
        }
        let seq = next_seq(&mut g);
        push_control(
            &mut g,
            ControlEnvelope {
                seq,
                sent_mono_us: now_us,
                payload: Some(payload),
            },
        );
    }

    /// Mac: handles a phone's BLE proximity record read by CoreBluetooth. Only a phone this Mac
    /// trusts (paired by QR, or the current peer) may change the mount state; returns whether
    /// the record was accepted. The record is unauthenticated (its fingerprint is public), so
    /// it only ever moves the session between Idle and Armed, never opens a connection.
    pub(crate) fn ingest_ble_proximity(&self, payload: &[u8]) -> Result<bool, String> {
        let endpoint = BleProximityEndpoint::from_gatt_bytes(payload).map_err(|e| e.to_string())?;
        let trusted = {
            let g = self.inner.lock().expect("runtime mutex");
            g.trusted_peer_keys
                .iter()
                .flatten()
                .chain(g.paired_peer_pub.iter())
                .any(|key| lensbridge_crypto::public_key_fingerprint(key) == endpoint.fp)
        };
        if trusted {
            self.report_stationary_mount(endpoint.mounted);
        }
        Ok(trusted)
    }

    pub(crate) fn report_stationary_mount(&self, mounted: bool) {
        let now_us = self.mono_us();
        let mut g = self.inner.lock().expect("runtime mutex");
        g.stationary_mount_active = mounted;
        let cmds = g.session.on_stationary_mount_changed(mounted);
        enqueue_session_commands(&mut g, cmds, now_us);
    }

    pub(crate) fn report_thermal_and_battery(
        &self,
        battery_percent: u32,
        is_charging: bool,
        thermal_level: u32,
    ) {
        let mut g = self.inner.lock().expect("runtime mutex");
        g.battery_percent = battery_percent.min(100);
        g.is_charging = is_charging;
        g.thermal_status = match thermal_level {
            0 => ThermalStatus::None,
            1 => ThermalStatus::Light,
            2 => ThermalStatus::Moderate,
            3 => ThermalStatus::Severe,
            _ => ThermalStatus::Critical,
        };
    }

    pub(crate) fn drain_android_commands(&self) -> Vec<FfiAndroidHardwareCommand> {
        let mut g = self.inner.lock().expect("runtime mutex");
        g.android_hw_commands.drain(..).collect()
    }

    pub(crate) fn snapshot_status(&self) -> FfiSessionStatus {
        let g = self.inner.lock().expect("runtime mutex");
        let phase_str = match g.session.phase() {
            SessionPhase::Idle => "idle",
            SessionPhase::Armed => "armed",
            SessionPhase::Negotiating => "negotiating",
            SessionPhase::StreamingUsb => "streaming_usb",
            SessionPhase::StreamingWifi => "streaming_wifi",
            SessionPhase::FailoverHandover => "failover_handover",
        };
        let transport_str = match g.session.active_transport() {
            TransportKind::UsbAoa => "USB AOA 2.0",
            TransportKind::UsbAdb => "USB ADB Direct",
            TransportKind::UsbNcm => "USB CDC-NCM",
            TransportKind::Wifi5ghz => "Wi-Fi 5 GHz",
            TransportKind::Wifi24ghz => "Wi-Fi 2.4 GHz",
            TransportKind::Unspecified => {
                if g.session.is_control_link_connected() {
                    "Connected LAN"
                } else {
                    "Standby"
                }
            }
        };
        let thermal_str = match g.thermal_status {
            ThermalStatus::None => "nominal",
            ThermalStatus::Light => "light",
            ThermalStatus::Moderate => "moderate",
            ThermalStatus::Severe => "severe",
            ThermalStatus::Critical => "critical",
        };
        let demand = g.session.demand();
        let local_fps = match g.last_video_frame_at {
            Some(t) if t.elapsed() < Duration::from_secs(1) => g.fps,
            _ => 0.0,
        };
        let is_host = self.listeners_running.load(Ordering::SeqCst);
        let (encoded_fps, received_fps) = if is_host {
            (g.peer_encoded_fps, local_fps)
        } else {
            (local_fps, 0.0)
        };
        FfiSessionStatus {
            phase: phase_str.to_string(),
            paired_device_name: g.paired_peer_name.clone(),
            active_transport: transport_str.to_string(),
            cmio_consumer_count: demand.cmio_client_count,
            requested_width: demand.requested_width,
            requested_height: demand.requested_height,
            requested_fps: demand.requested_fps,
            bitrate_kbps: g.bitrate_kbps,
            encoded_fps,
            received_fps,
            rtt_us: g.rtt_us,
            packet_loss_ppm: g.packet_loss_ppm,
            battery_percent: g.battery_percent,
            is_charging: g.is_charging,
            thermal_state: thermal_str.to_string(),
            active_lens_id: g.active_lens_id.clone(),
            active_zoom_ratio: g.active_zoom_ratio,
            exposure_ev: g.exposure_ev,
            torch_enabled: g.torch_enabled,
            desk_view_enabled: g.desk_view_enabled,
            oled_blackout_enabled: g.oled_blackout_enabled,
            stationary_mount_active: g.stationary_mount_active,
        }
    }

    pub(crate) fn scan_usb_and_adb(&self) -> Vec<FfiDiscoveredPeer> {
        let mut peers = Vec::new();
        if let Ok(adb_list) = PureRustAdbClient::default().list_devices(Duration::from_millis(250)) {
            for dev in adb_list {
                if dev.state == "device" {
                    peers.push(FfiDiscoveredPeer {
                        device_id: dev.serial.clone(),
                        display_name: dev.model.unwrap_or_else(|| format!("Android ({})", dev.serial)),
                        transport: "USB ADB Direct".to_string(),
                        endpoint: format!("adb:{}", dev.serial),
                    });
                }
            }
        }
        #[cfg(target_os = "macos")]
        if let Ok(usb_list) = lensbridge_transport::usb_aoa::enumerate_macos_android_usb_devices() {
            for usb in usb_list {
                let label = usb
                    .product_string
                    .clone()
                    .unwrap_or_else(|| format!("{} Phone", usb.oem_name));
                peers.push(FfiDiscoveredPeer {
                    device_id: usb
                        .serial_number
                        .unwrap_or_else(|| format!("{:04x}:{:04x}", usb.vendor_id, usb.product_id)),
                    display_name: label,
                    transport: if usb.already_in_aoa_mode {
                        "USB AOA 2.0 (Active)".to_string()
                    } else {
                        format!("USB ({})", usb.oem_name)
                    },
                    endpoint: format!("usb:{:04x}:{:04x}", usb.vendor_id, usb.product_id),
                });
            }
        }
        peers
    }

    pub(crate) fn build_ble_gatt_payload(
        &self,
        candidate_ips: Vec<String>,
        mounted: bool,
    ) -> Result<Vec<u8>, String> {
        let g = self.inner.lock().expect("runtime mutex");
        let ep = BleProximityEndpoint {
            v: 1,
            fp: g.identity.public_fingerprint(),
            name: g.device_name.clone(),
            ctrl_port: g.control_port,
            udp_port: g.media_udp_port,
            ips: candidate_ips,
            mounted,
        };
        ep.to_gatt_bytes().map_err(|e| e.to_string())
    }
}

/// Nanoseconds on the system host clock. On macOS this is `CLOCK_UPTIME_RAW`, identical to
/// `mach_absolute_time()` after timebase conversion and so to `CMClockGetHostTimeClock`,
/// `DispatchTime.uptimeNanoseconds` and the HAL audio driver's timestamps. Elsewhere
/// `CLOCK_MONOTONIC`.
pub(crate) fn host_clock_ns() -> u64 {
    #[cfg(target_vendor = "apple")]
    let clock = libc::CLOCK_UPTIME_RAW;
    #[cfg(not(target_vendor = "apple"))]
    let clock = libc::CLOCK_MONOTONIC;
    let mut ts = libc::timespec {
        tv_sec: 0,
        tv_nsec: 0,
    };
    // SAFETY: `ts` is a valid out-pointer and `clock` a supported clock id.
    unsafe { libc::clock_gettime(clock, &mut ts) };
    ts.tv_sec as u64 * 1_000_000_000 + ts.tv_nsec as u64
}

/// How long to wait for a fixed LensBridge port held by a previous, still-exiting instance.
const PREFERRED_PORT_BIND_WAIT: Duration = Duration::from_secs(3);

/// Binds `preferred` (retrying every 100 ms for up to `wait`), then falls back to an ephemeral
/// port (`0`) only if it is still taken, e.g. by a second running instance.
fn bind_preferred_port<T>(
    preferred: u16,
    wait: Duration,
    mut bind: impl FnMut(u16) -> std::io::Result<T>,
) -> std::io::Result<T> {
    let deadline = Instant::now() + wait;
    loop {
        match bind(preferred) {
            Ok(sock) => return Ok(sock),
            Err(e) if e.kind() == std::io::ErrorKind::AddrInUse && Instant::now() < deadline => {
                thread::sleep(Duration::from_millis(100));
            }
            Err(_) => return bind(0),
        }
    }
}

/// Maps a reassembled frame's Android capture PTS onto the Mac host clock.
///
/// Config-only video frames (parameter sets / SEI) carry no picture and are often stamped
/// with a placeholder PTS (Android `onOutputFormatChanged`). Feeding one to the clock
/// synchronizer would anchor the whole session's timeline to it, so they bypass it.
fn map_frame_pts_to_mac_ns(
    clk: &mut KalmanClockSynchronizer,
    frame: &lensbridge_transport::reassembly::ReassembledFrame,
    now_ns: u64,
) -> u64 {
    let config_only = frame.stream_id == StreamId::Video && frame.is_config && !frame.is_idr;
    if config_only {
        return now_ns;
    }
    clk.map_capture_pts_us_to_mac_ns(frame.capture_pts_us, now_ns, frame.clock_discontinuity)
}

/// How often the Mac checks ADB for newly attached phones to `adb reverse`.
const ADB_REVERSE_POLL_INTERVAL: Duration = Duration::from_secs(2);

/// How long a failed reconnect browses mDNS for the paired Mac.
const MDNS_RECONNECT_BROWSE: Duration = Duration::from_millis(1_500);

/// Control addresses at which mDNS found the host with `fingerprint`, excluding `already_tried`.
fn mdns_addresses_for_host(
    records: &[MdnsHostRecord],
    fingerprint: &str,
    already_tried: SocketAddr,
) -> Vec<SocketAddr> {
    records
        .iter()
        .filter(|r| r.fingerprint == fingerprint)
        .flat_map(|r| {
            r.ipv4
                .iter()
                .map(move |ip| SocketAddr::new(IpAddr::V4(*ip), r.control_port))
        })
        .filter(|a| *a != already_tried)
        .collect()
}

/// Queues `env` for the control writer thread and wakes it immediately.
fn push_control(g: &mut RuntimeInner, env: ControlEnvelope) {
    g.control_tx_queue.push_back(env);
    g.control_tx_cv.notify_all();
}

fn next_seq(g: &mut RuntimeInner) -> u64 {
    let s = g.next_control_seq;
    g.next_control_seq = g.next_control_seq.wrapping_add(1);
    s
}

fn enqueue_session_commands(g: &mut RuntimeInner, cmds: Vec<SessionCommand>, now_us: u64) {
    for cmd in cmds {
        let payload = match cmd {
            // The phone always dials the Mac: over the cable through the `adb reverse` that
            // `run_adb_reverse_watcher` installs, otherwise over Wi-Fi. There is no
            // Mac-initiated connection to open, so this needs no control message.
            SessionCommand::ConnectTransport(_) => continue,
            SessionCommand::SendStartStream(spec) => Some(Payload::StartStream(StartStream {
                video: Some(spec),
                enable_audio: true,
                preferred_lens_id: g.active_lens_id.clone(),
                zoom_ratio: g.active_zoom_ratio,
                oled_blackout: g.oled_blackout_enabled,
            })),
            SessionCommand::SendUpdateFormat(spec) => {
                let count = g.session.demand().cmio_client_count;
                Some(Payload::UpdateStreamFormat(UpdateStreamFormat {
                    video: Some(spec),
                    active_consumer_count: count,
                }))
            }
            SessionCommand::SendRequestKeyframe(reason) => {
                Some(Payload::RequestKeyframe(RequestKeyframe {
                    last_good_frame_id: 0,
                    reason: reason.to_string(),
                }))
            }
            SessionCommand::SendStopStream {
                enter_armed_standby,
            } => Some(Payload::StopStream(StopStream {
                reason: "no_active_consumers".to_string(),
                enter_armed_standby,
            })),
        };
        if let Some(p) = payload {
            let seq = next_seq(g);
            push_control(
                g,
                ControlEnvelope {
                    seq,
                    sent_mono_us: now_us,
                    payload: Some(p),
                },
            );
        }
    }
}

fn read_next_envelope(
    stream: &mut TcpStream,
    rx_buf: &mut BytesMut,
) -> Result<ControlEnvelope, String> {
    let mut tmp = [0u8; 2048];
    loop {
        if let Some(env) = try_decode_framed_envelope(rx_buf).map_err(|e| e.to_string())? {
            return Ok(env);
        }
        let n = stream.read(&mut tmp).map_err(|e| e.to_string())?;
        if n == 0 {
            return Err("control stream closed during handshake".into());
        }
        rx_buf.extend_from_slice(&tmp[..n]);
    }
}

/// Helper constructors for camera control Protobuf payloads invoked by `api.rs`.
pub(crate) fn make_set_lens_payload(lens_id: String, zoom_ratio: f32) -> Payload {
    Payload::SetLens(SetLens {
        lens_id,
        facing: 0,
        default_zoom_ratio: zoom_ratio,
    })
}

pub(crate) fn make_set_zoom_payload(zoom_ratio: f32) -> Payload {
    Payload::SetZoomRatio(SetZoomRatio {
        zoom_ratio,
        smooth_ramp: true,
    })
}

pub(crate) fn make_set_ev_payload(ev_offset: f32) -> Payload {
    Payload::SetExposureCompensation(SetExposureCompensation { ev_offset })
}

pub(crate) fn make_toggle_torch_payload(enabled: bool) -> Payload {
    Payload::ToggleTorch(ToggleTorch { enabled })
}

pub(crate) fn make_desk_view_payload(enabled: bool, tilt_deg: f32) -> Payload {
    Payload::SetDeskView(SetDeskView {
        enabled,
        homography_tilt_deg: tilt_deg,
        desk_zoom_scale: 1.0,
    })
}

pub(crate) fn make_oled_blackout_payload(enabled: bool) -> Payload {
    Payload::SetOledBlackout(SetOledBlackout { enabled })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mac_received_fps_comes_from_decoded_frames_not_phone_telemetry() {
        let mac = BridgeRuntime::new_for_test();
        mac.init_node("FPS Mac".into(), None, None, true)
            .expect("init mac");

        // The phone claims 60 fps, but nothing has reached the Mac.
        mac.handle_inbound_host_envelope(ControlEnvelope {
            seq: 1,
            sent_mono_us: 0,
            payload: Some(Payload::DeviceTelemetry(lensbridge_proto::DeviceTelemetry {
                encoded_fps: 60.0,
                ..Default::default()
            })),
        });
        let s = mac.snapshot_status();
        assert_eq!(s.encoded_fps, 60.0);
        assert_eq!(s.received_fps, 0.0, "telemetry must not masquerade as received video");

        // ~60 fps of decoded frames for just over one measurement window.
        let start = Instant::now();
        while start.elapsed() < Duration::from_millis(520) {
            mac.record_video_frame_for_fps();
            thread::sleep(Duration::from_millis(16));
        }
        let s = mac.snapshot_status();
        assert!(s.received_fps > 30.0, "received_fps {}", s.received_fps);
        assert_eq!(s.encoded_fps, 60.0);

        // Frames stop: the received rate must drop to 0 instead of freezing.
        thread::sleep(Duration::from_millis(1_050));
        assert_eq!(mac.snapshot_status().received_fps, 0.0);
    }

    fn reassembled(is_idr: bool, is_config: bool, pts_us: u64) -> lensbridge_transport::reassembly::ReassembledFrame {
        lensbridge_transport::reassembly::ReassembledFrame {
            stream_id: StreamId::Video,
            codec: WireCodecId::Hevc,
            frame_id: 0,
            capture_pts_us: pts_us,
            is_idr,
            is_config,
            rotation: RotationQuadrant::Deg0,
            mirror_horizontal: false,
            clock_discontinuity: false,
            recovered_via_fec: false,
            payload: Vec::new(),
        }
    }

    #[test]
    fn config_only_frame_with_placeholder_pts_does_not_anchor_the_clock() {
        let mut clk = KalmanClockSynchronizer::default();
        let now_ns = 1_000_000_000u64;
        // onOutputFormatChanged config stamped 0, then the real IDR ~5000 s after boot.
        assert_eq!(map_frame_pts_to_mac_ns(&mut clk, &reassembled(false, true, 0), now_ns), now_ns);
        let idr_ns = map_frame_pts_to_mac_ns(
            &mut clk,
            &reassembled(true, true, 5_000_000_000),
            now_ns + 2_000_000,
        );
        let skew = idr_ns as i128 - (now_ns + 2_000_000) as i128;
        assert!(
            skew.abs() < 50_000_000,
            "IDR must map near its arrival time, got {skew} ns away"
        );
    }

    #[test]
    fn partial_h264_config_buffer_is_cached_but_not_sent() {
        let mac = BridgeRuntime::new_for_test();
        let android = BridgeRuntime::new_for_test();
        mac.init_node("Cfg Mac".into(), None, None, true).expect("init mac");
        android.init_node("Cfg Phone".into(), None, None, false).expect("init phone");
        let ticket = mac.create_qr_ticket(vec!["127.0.0.1".into()]).expect("qr");
        android
            .pair_android_from_qr(ticket.qr_uri, "Cfg Phone".into())
            .expect("pair");

        let sps = [0u8, 0, 0, 1, 0x67, 0x42, 0x00, 0x1F];
        let pps = [0u8, 0, 0, 1, 0x68, 0xCE, 0x3C, 0x80];
        // csd-0 alone: SPS without PPS produces no wire content.
        assert_eq!(
            android.push_android_encoded_video(&sps, 1, true, false, 0, false),
            Ok(0)
        );
        // csd-1 completes the parameter sets: SPS+PPS are sent.
        let sent = android
            .push_android_encoded_video(&pps, 1, true, false, 0, false)
            .expect("send");
        assert!(sent >= 1);
    }

    fn paired_pair(tag: &str) -> (Arc<BridgeRuntime>, Arc<BridgeRuntime>) {
        let mac = BridgeRuntime::new_for_test();
        let android = BridgeRuntime::new_for_test();
        mac.init_node(format!("{tag} Mac"), None, None, true).expect("init mac");
        android
            .init_node(format!("{tag} Phone"), None, None, false)
            .expect("init phone");
        mac.set_companion_preview_open(true);
        (mac, android)
    }

    fn pair(mac: &Arc<BridgeRuntime>, android: &Arc<BridgeRuntime>) {
        let ticket = mac.create_qr_ticket(vec!["127.0.0.1".into()]).expect("qr");
        android
            .pair_android_from_qr(ticket.qr_uri, "Phone".into())
            .expect("pair");
        thread::sleep(Duration::from_millis(100));
    }

    fn is_streaming(rt: &BridgeRuntime) -> bool {
        matches!(rt.snapshot_status().phase.as_str(), "streaming_usb" | "streaming_wifi")
    }

    #[test]
    fn android_stops_streaming_when_the_mac_goes_silent() {
        let (mac, android) = paired_pair("Silent-Mac");
        android.liveness_timeout_ms.store(400, Ordering::Relaxed);
        pair(&mac, &android);
        assert!(is_streaming(&android));
        assert!(android.sender_media.lock().unwrap().is_some());

        // Mac stops pinging (quit, slept, or Wi-Fi dropped without a TCP FIN).
        mac.suppress_heartbeats.store(true, Ordering::Relaxed);
        thread::sleep(Duration::from_millis(1_000));
        assert!(!is_streaming(&android), "phase {}", android.snapshot_status().phase);
        assert!(
            android.sender_media.lock().unwrap().is_none(),
            "UDP sender must be torn down"
        );
        assert!(
            android
                .drain_android_commands()
                .iter()
                .any(|c| c.command_type == "stop_stream"),
            "camera must be told to stop"
        );
    }

    #[test]
    fn mac_drops_the_link_when_the_phone_goes_silent() {
        let (mac, android) = paired_pair("Silent-Phone");
        mac.liveness_timeout_ms.store(400, Ordering::Relaxed);
        pair(&mac, &android);
        assert!(is_streaming(&mac));

        android.suppress_heartbeats.store(true, Ordering::Relaxed);
        thread::sleep(Duration::from_millis(1_000));
        assert!(!is_streaming(&mac), "phase {}", mac.snapshot_status().phase);
    }

    #[test]
    fn idle_link_stays_up_on_heartbeats_alone() {
        let (mac, android) = paired_pair("Idle");
        for rt in [&mac, &android] {
            rt.heartbeat_interval_ms.store(100, Ordering::Relaxed);
            rt.liveness_timeout_ms.store(400, Ordering::Relaxed);
        }
        pair(&mac, &android);
        // No camera controls, no video: only ClockPing / ClockPong / telemetry flow.
        thread::sleep(Duration::from_millis(1_200));
        assert!(is_streaming(&mac), "mac phase {}", mac.snapshot_status().phase);
        assert!(is_streaming(&android), "phone phase {}", android.snapshot_status().phase);
    }

    #[test]
    fn preferred_port_is_reclaimed_after_a_previous_instance_releases_it() {
        let held = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let port = held.local_addr().unwrap().port();
        let releaser = thread::spawn(move || {
            thread::sleep(Duration::from_millis(300));
            drop(held);
        });
        let got = bind_preferred_port(port, Duration::from_secs(2), |p| {
            TcpListener::bind(("127.0.0.1", p))
        })
        .unwrap();
        assert_eq!(got.local_addr().unwrap().port(), port, "must not fall back to a random port");
        releaser.join().unwrap();

        // Still taken after the wait: fall back rather than fail.
        let busy = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let busy_port = busy.local_addr().unwrap().port();
        let fallback = bind_preferred_port(busy_port, Duration::from_millis(200), |p| {
            TcpListener::bind(("127.0.0.1", p))
        })
        .unwrap();
        assert_ne!(fallback.local_addr().unwrap().port(), busy_port);
    }

    #[test]
    fn android_disconnect_stops_media_and_closes_the_mac_link_promptly() {
        let (mac, android) = paired_pair("Teardown");
        pair(&mac, &android);
        assert!(is_streaming(&mac) && is_streaming(&android));

        android.disconnect_peer();
        assert!(!is_streaming(&android));
        assert!(android.sender_media.lock().unwrap().is_none());
        // Well under the 5 s liveness timeout: the socket itself was closed.
        thread::sleep(Duration::from_millis(600));
        assert!(!is_streaming(&mac), "mac phase {}", mac.snapshot_status().phase);
    }

    #[test]
    fn mac_rejects_ik_reconnect_from_a_phone_it_never_paired() {
        let (mac, phone) = paired_pair("Pinning");
        pair(&mac, &phone);
        let trusted = mac.trusted_peer_keys().expect("QR pairing pins the phone");
        assert_eq!(trusted.len(), 1);
        let mac_pub = mac.inner.lock().unwrap().identity.public_key_b64();
        let port = mac.inner.lock().unwrap().control_port;

        // The paired phone may reconnect with IK.
        phone.disconnect_peer();
        thread::sleep(Duration::from_millis(100));
        phone
            .connect_paired_host("127.0.0.1".into(), port, mac_pub.clone(), "Phone".into())
            .expect("paired phone reconnects");
        phone.disconnect_peer();
        thread::sleep(Duration::from_millis(100));

        // A stranger that learned the Mac's public key (e.g. from an old QR) may not.
        let stranger = BridgeRuntime::new_for_test();
        stranger.init_node("Stranger".into(), None, None, false).unwrap();
        let err = stranger
            .connect_paired_host("127.0.0.1".into(), port, mac_pub, "Stranger".into())
            .expect_err("unpaired key must be rejected");
        assert!(!err.is_empty());
        assert!(stranger.sender_media.lock().unwrap().is_none());
        assert_eq!(mac.trusted_peer_keys().unwrap(), trusted, "stranger not pinned");
    }

    #[test]
    fn unconfigured_mac_pins_the_first_ik_phone_only() {
        let (mac, phone) = paired_pair("Tofu");
        pair(&mac, &phone);
        // Simulate a Mac upgraded from a build without pinning: app never configured keys.
        mac.inner.lock().unwrap().trusted_peer_keys = None;
        let mac_pub = mac.inner.lock().unwrap().identity.public_key_b64();
        let port = mac.inner.lock().unwrap().control_port;
        phone.disconnect_peer();
        thread::sleep(Duration::from_millis(100));
        phone
            .connect_paired_host("127.0.0.1".into(), port, mac_pub.clone(), "Phone".into())
            .expect("existing pairing keeps working after upgrade");
        assert_eq!(mac.trusted_peer_keys().unwrap().len(), 1);

        let stranger = BridgeRuntime::new_for_test();
        stranger.init_node("Stranger".into(), None, None, false).unwrap();
        assert!(stranger
            .connect_paired_host("127.0.0.1".into(), port, mac_pub, "Stranger".into())
            .is_err());
    }

    #[test]
    fn mac_accepts_ble_mount_state_only_from_a_trusted_phone() {
        let (mac, phone) = paired_pair("Ble");
        pair(&mac, &phone);
        let mounted = phone.build_ble_gatt_payload(vec!["192.168.1.9".into()], true).unwrap();
        assert_eq!(mac.ingest_ble_proximity(&mounted), Ok(true));
        assert!(mac.snapshot_status().stationary_mount_active);

        let stranger = BridgeRuntime::new_for_test();
        stranger.init_node("Stranger".into(), None, None, false).unwrap();
        let spoofed = stranger.build_ble_gatt_payload(vec![], false).unwrap();
        assert_eq!(mac.ingest_ble_proximity(&spoofed), Ok(false));
        assert!(mac.snapshot_status().stationary_mount_active, "stranger cannot change it");

        let handheld = phone.build_ble_gatt_payload(vec![], false).unwrap();
        assert_eq!(mac.ingest_ble_proximity(&handheld), Ok(true));
        assert!(!mac.snapshot_status().stationary_mount_active);

        assert!(mac.ingest_ble_proximity(b"not json").is_err());
    }

    fn mac_audio_blocks(mac: &BridgeRuntime) -> u64 {
        mac.audio_rx.lock().unwrap().blocks_received
    }

    fn wait_for_audio_blocks(mac: &BridgeRuntime, at_least: u64) -> u64 {
        let deadline = Instant::now() + Duration::from_secs(2);
        while mac_audio_blocks(mac) < at_least && Instant::now() < deadline {
            thread::sleep(Duration::from_millis(10));
        }
        mac_audio_blocks(mac)
    }

    #[test]
    fn mac_plays_audio_from_a_new_session_whose_frame_ids_restart() {
        let (mac, phone) = paired_pair("Audio");
        pair(&mac, &phone);
        for _ in 0..60 {
            phone.push_android_audio_f32(&[0.05f32; 960], 1_000).unwrap();
        }
        assert_eq!(wait_for_audio_blocks(&mac, 60), 60);

        // Reconnect: the phone's audio frame ids start from 0 again.
        let mac_pub = mac.inner.lock().unwrap().identity.public_key_b64();
        let port = mac.inner.lock().unwrap().control_port;
        phone.disconnect_peer();
        thread::sleep(Duration::from_millis(100));
        phone
            .connect_paired_host("127.0.0.1".into(), port, mac_pub, "Phone".into())
            .unwrap();
        for _ in 0..5 {
            phone.push_android_audio_f32(&[0.05f32; 960], 1_000).unwrap();
        }
        assert_eq!(wait_for_audio_blocks(&mac, 65), 65, "new session's audio is played");
    }

    fn small_hevc_idr() -> Vec<u8> {
        let mut idr = Vec::new();
        idr.extend_from_slice(&[0, 0, 0, 1, 0x40, 0x01, 0x0C, 0x01, 0xFF]);
        idr.extend_from_slice(&[0, 0, 0, 1, 0x42, 0x01, 0x01, 0x60, 0x00]);
        idr.extend_from_slice(&[0, 0, 0, 1, 0x44, 0x01, 0xC1, 0x73]);
        idr.extend_from_slice(&[0, 0, 0, 1, 0x26, 0x01]);
        idr.extend((0..20_000).map(|i| (i % 251) as u8 | 1));
        idr
    }

    #[test]
    fn usb_phone_tunnels_media_over_tcp_and_the_mac_decodes_it() {
        let (mac, phone) = paired_pair("Tunnel");
        mac.media_tunnel_enabled.store(true, Ordering::Relaxed);
        // The phone reaches the Mac at loopback, as it does through `adb reverse`.
        pair(&mac, &phone);
        assert!(matches!(
            phone.sender_media.lock().unwrap().as_ref().expect("sender").link,
            MediaLink::Tunnel(_)
        ));

        phone
            .push_android_encoded_video(&small_hevc_idr(), 1_000, false, true, 0, false)
            .expect("send keyframe");
        let deadline = Instant::now() + Duration::from_secs(2);
        while mac.inner.lock().unwrap().last_video_frame_at.is_none() && Instant::now() < deadline {
            thread::sleep(Duration::from_millis(10));
        }
        assert!(mac.inner.lock().unwrap().last_video_frame_at.is_some(), "keyframe reassembled");
        assert!(mac.tunnel_datagrams_received.load(Ordering::Relaxed) > 10);
    }

    #[test]
    fn wifi_phones_keep_sending_media_over_udp() {
        // Tunnel off (as for a phone on Wi-Fi): loopback test phones get plain UDP.
        let (mac, phone) = paired_pair("NoTunnel");
        pair(&mac, &phone);
        assert!(matches!(
            phone.sender_media.lock().unwrap().as_ref().expect("sender").link,
            MediaLink::Udp { .. }
        ));
        phone
            .push_android_encoded_video(&small_hevc_idr(), 1_000, false, true, 0, false)
            .expect("send keyframe");
        thread::sleep(Duration::from_millis(300));
        assert!(mac.inner.lock().unwrap().last_video_frame_at.is_some());
        assert_eq!(mac.tunnel_datagrams_received.load(Ordering::Relaxed), 0);
    }

    #[test]
    fn reconnect_prefers_the_usb_path_over_a_dead_wifi_address() {
        let (mac, phone) = paired_pair("UsbFirst");
        pair(&mac, &phone);
        let mac_pub = mac.inner.lock().unwrap().identity.public_key_b64();
        let port = mac.inner.lock().unwrap().control_port;
        phone.disconnect_peer();
        thread::sleep(Duration::from_millis(100));

        // TEST-NET-1: never answers, so trying it first would hang for the connect timeout.
        let t = Instant::now();
        phone
            .connect_paired_host("192.0.2.1".into(), port, mac_pub, "Phone".into())
            .expect("reaches the Mac over the cable");
        assert!(t.elapsed() < Duration::from_secs(1), "took {:?}", t.elapsed());
    }

    #[test]
    fn mdns_fallback_offers_only_the_pinned_hosts_other_addresses() {
        let rec = |fp: &str, ips: &[&str], port: u16| MdnsHostRecord {
            instance: fp.into(),
            display_name: "Mac".into(),
            fingerprint: fp.into(),
            ipv4: ips.iter().map(|ip| ip.parse().unwrap()).collect(),
            control_port: port,
            media_udp_port: port + 1,
        };
        let records = vec![
            rec("0badc0de", &["192.168.1.50"], 55501),
            rec("a1b2c3d4", &["10.0.0.9", "192.168.1.42"], 55501),
        ];
        let tried: SocketAddr = "192.168.1.42:55501".parse().unwrap();
        assert_eq!(
            mdns_addresses_for_host(&records, "a1b2c3d4", tried),
            vec!["10.0.0.9:55501".parse::<SocketAddr>().unwrap()],
        );
        assert!(mdns_addresses_for_host(&records, "ffffffff", tried).is_empty());
    }

    /// Uses real multicast, so not part of the default run:
    /// `cargo test -p lensbridge-ffi -- --ignored`.
    #[test]
    #[ignore]
    fn reconnect_finds_a_mac_whose_saved_address_went_stale_via_mdns() {
        let (mac, phone) = paired_pair("Mdns");
        pair(&mac, &phone);
        let mac_pub = mac.inner.lock().unwrap().identity.public_key_b64();
        phone.disconnect_peer();
        thread::sleep(Duration::from_millis(100));

        // Nothing listens on the saved port any more (e.g. the Mac's address changed).
        let stale = TcpListener::bind("127.0.0.1:0").unwrap();
        let stale_port = stale.local_addr().unwrap().port();
        drop(stale);

        assert!(phone
            .connect_paired_host("127.0.0.1".into(), stale_port, mac_pub.clone(), "Phone".into())
            .is_err(), "without the fallback the stale address fails");

        phone.mdns_reconnect_fallback.store(true, Ordering::Relaxed);
        phone
            .connect_paired_host("127.0.0.1".into(), stale_port, mac_pub, "Phone".into())
            .expect("found over mDNS by the pinned key's fingerprint");
        let deadline = Instant::now() + Duration::from_secs(2);
        while !is_streaming(&mac) && Instant::now() < deadline {
            thread::sleep(Duration::from_millis(20));
        }
        assert!(is_streaming(&mac), "mac phase {}", mac.snapshot_status().phase);
    }

    /// Relays one phone connection to the Mac, recording Mac->phone bytes. With `tamper`,
    /// flips a bit in every phone->Mac chunk after the first (the plaintext `PairInit`).
    fn spawn_recording_proxy(mac_port: u16, tamper: bool) -> (u16, Arc<Mutex<Vec<u8>>>) {
        use std::net::Shutdown;
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let proxy_port = listener.local_addr().unwrap().port();
        let captured = Arc::new(Mutex::new(Vec::new()));
        let cap = Arc::clone(&captured);
        thread::spawn(move || {
            let (phone, _) = listener.accept().unwrap();
            let mac = TcpStream::connect(("127.0.0.1", mac_port)).unwrap();
            let (mut phone_r, mut mac_w) = (phone.try_clone().unwrap(), mac.try_clone().unwrap());
            thread::spawn(move || {
                let mut buf = [0u8; 4096];
                let mut chunks = 0;
                while let Ok(n) = phone_r.read(&mut buf) {
                    if n == 0 {
                        break;
                    }
                    chunks += 1;
                    if tamper && chunks > 1 {
                        buf[n - 1] ^= 0x01;
                    }
                    if mac_w.write_all(&buf[..n]).is_err() {
                        break;
                    }
                }
                let _ = mac_w.shutdown(Shutdown::Both);
            });
            let (mut mac_r, mut phone_w) = (mac, phone);
            let mut buf = [0u8; 4096];
            while let Ok(n) = mac_r.read(&mut buf) {
                if n == 0 {
                    break;
                }
                cap.lock().unwrap().extend_from_slice(&buf[..n]);
                if phone_w.write_all(&buf[..n]).is_err() {
                    break;
                }
            }
            let _ = phone_w.shutdown(Shutdown::Both);
        });
        (proxy_port, captured)
    }

    /// Pairs by QR, then reconnects with IK through a recording proxy.
    fn reconnect_through_proxy(
        tag: &str,
        tamper: bool,
    ) -> (Arc<BridgeRuntime>, Arc<BridgeRuntime>, Arc<Mutex<Vec<u8>>>) {
        let (mac, phone) = paired_pair(tag);
        for rt in [&mac, &phone] {
            rt.heartbeat_interval_ms.store(100, Ordering::Relaxed);
        }
        pair(&mac, &phone);
        let mac_pub = mac.inner.lock().unwrap().identity.public_key_b64();
        let port = mac.inner.lock().unwrap().control_port;
        phone.disconnect_peer();
        thread::sleep(Duration::from_millis(150));

        let (proxy_port, captured) = spawn_recording_proxy(port, tamper);
        phone
            .connect_paired_host("127.0.0.1".into(), proxy_port, mac_pub, "Phone".into())
            .expect("IK reconnect via proxy");
        thread::sleep(Duration::from_millis(200));
        (mac, phone, captured)
    }

    #[test]
    fn camera_commands_are_not_readable_on_the_wire() {
        let (mac, phone, captured) = reconnect_through_proxy("Wire", false);
        let marker = "lens-MARKER-7f3a9c";
        phone.drain_android_commands();
        mac.enqueue_camera_control(make_set_lens_payload(marker.into(), 2.0));
        thread::sleep(Duration::from_millis(300));

        assert!(
            phone.drain_android_commands().iter().any(|c| c.lens_id == marker),
            "phone must still receive the command"
        );
        let wire = captured.lock().unwrap().clone();
        assert!(wire.len() > 100, "proxy saw the session");
        assert!(
            !wire.windows(marker.len()).any(|w| w == marker.as_bytes()),
            "lens id travelled in plaintext"
        );
    }

    #[test]
    fn tampered_control_frame_closes_the_link() {
        let (mac, _phone, _) = reconnect_through_proxy("Tamper", true);
        // Phone telemetry (every 100 ms) arrives with a flipped bit: the Mac must drop the
        // link at once, long before the 5 s liveness timeout.
        thread::sleep(Duration::from_millis(500));
        assert!(!is_streaming(&mac), "mac phase {}", mac.snapshot_status().phase);
    }

    #[test]
    fn qr_pairing_reports_the_ip_that_connected_and_the_mac_fingerprint() {
        let (mac, phone) = paired_pair("Endpoint");
        // First candidate (TEST-NET-3) is unreachable, so pairing succeeds via loopback.
        let ticket = mac
            .create_qr_ticket(vec!["203.0.113.7".into(), "127.0.0.1".into()])
            .expect("qr");
        let paired = phone
            .pair_android_from_qr(ticket.qr_uri, "Phone".into())
            .expect("pair");
        assert_eq!(paired.host_ip, "127.0.0.1", "pin the address that worked");
        assert_eq!(paired.control_port, ticket.control_port);
        assert_eq!(paired.host_fingerprint, ticket.host_fingerprint, "matches the Mac's screen");
        assert_eq!(
            paired.host_public_key_b64,
            mac.inner.lock().unwrap().identity.public_key_b64()
        );
        assert!(paired.host_name.contains("Endpoint"));
    }

    #[cfg(target_vendor = "apple")]
    #[test]
    fn host_clock_matches_mach_absolute_time() {
        #[allow(deprecated)]
        let (mach_ns, ours) = unsafe {
            let mut tb = libc::mach_timebase_info { numer: 0, denom: 0 };
            libc::mach_timebase_info(&mut tb);
            let ticks = libc::mach_absolute_time();
            let ours = host_clock_ns();
            (ticks as u128 * tb.numer as u128 / tb.denom as u128, ours as u128)
        };
        let diff = ours.abs_diff(mach_ns);
        assert!(diff < 1_000_000, "host clock off mach_absolute_time by {diff} ns");
    }

    #[test]
    fn mac_measures_rtt_from_clock_pongs_and_phone_telemetry_cannot_zero_it() {
        let (mac, phone) = paired_pair("Rtt");
        for rt in [&mac, &phone] {
            rt.heartbeat_interval_ms.store(50, Ordering::Relaxed);
        }
        pair(&mac, &phone);
        // Phone telemetry (rtt_us = 0, loss = 0) arrives every 50 ms alongside the pongs.
        thread::sleep(Duration::from_millis(600));
        let status = mac.snapshot_status();
        assert!(status.rtt_us > 0, "RTT must come from ClockPing/ClockPong");
        assert!(status.rtt_us < 100_000, "loopback RTT {} us", status.rtt_us);
    }

    #[test]
    fn receiver_loss_report_reaches_status_and_is_not_overwritten_by_phone() {
        let (mac, phone) = paired_pair("Loss");
        for rt in [&mac, &phone] {
            rt.heartbeat_interval_ms.store(50, Ordering::Relaxed);
        }
        pair(&mac, &phone);
        let start_kbps = mac.snapshot_status().bitrate_kbps;
        phone.drain_android_commands();
        mac.record_receiver_loss(40_000);
        thread::sleep(Duration::from_millis(400));
        assert_eq!(mac.snapshot_status().packet_loss_ppm, 40_000);

        // 4% loss is congestion: the governor must tell the phone to lower its bitrate.
        let lowered = phone
            .drain_android_commands()
            .into_iter()
            .filter(|c| c.command_type == "update_format")
            .map(|c| c.bitrate_kbps)
            .min();
        assert!(
            matches!(lowered, Some(k) if k < start_kbps),
            "expected update_format below {start_kbps} kbps, got {lowered:?}"
        );
    }

    #[test]
    fn audio_is_not_blocked_while_a_keyframe_is_being_paced() {
        let (mac, phone) = paired_pair("Pacing");
        pair(&mac, &phone);
        // Stretch keyframe pacing to 200 ms so lock contention is unmistakable (debug-build
        // AES-GCM packetization of 180 KB alone takes tens of ms, under the lock by design).
        phone
            .sender_media
            .lock()
            .unwrap()
            .as_mut()
            .expect("sender")
            .packetizer
            .set_idr_burst_spread_us(200_000);

        let mut idr = Vec::new();
        idr.extend_from_slice(&[0, 0, 0, 1, 0x40, 0x01, 0x0C, 0x01, 0xFF]);
        idr.extend_from_slice(&[0, 0, 0, 1, 0x42, 0x01, 0x01, 0x60, 0x00]);
        idr.extend_from_slice(&[0, 0, 0, 1, 0x44, 0x01, 0xC1, 0x73]);
        idr.extend_from_slice(&[0, 0, 0, 1, 0x26, 0x01]);
        idr.extend((0..180_000).map(|i| (i % 251) as u8 | 1));

        let video_phone = Arc::clone(&phone);
        let video = thread::spawn(move || {
            video_phone
                .push_android_encoded_video(&idr, 1_000, false, true, 0, false)
                .unwrap()
        });
        // Well into the pacing window, after packetization finished.
        thread::sleep(Duration::from_millis(100));
        let t = Instant::now();
        phone.push_android_audio_f32(&[0.05f32; 960], 1_000).unwrap();
        let audio_wait = t.elapsed();
        let video_elapsed_ok = !video.is_finished();
        assert!(video.join().unwrap() > 150);
        assert!(video_elapsed_ok, "keyframe must still be pacing when audio is pushed");
        assert!(
            audio_wait < Duration::from_millis(40),
            "audio waited {audio_wait:?} behind keyframe pacing"
        );
    }

    #[test]
    fn phone_camera_controls_never_pile_up_in_the_control_queue() {
        let (mac, phone) = paired_pair("Queue");
        for rt in [&mac, &phone] {
            rt.heartbeat_interval_ms.store(50, Ordering::Relaxed);
        }
        pair(&mac, &phone);
        for i in 0..1_000 {
            phone.enqueue_camera_control(make_set_zoom_payload(1.0 + i as f32 / 1_000.0));
        }
        phone.enqueue_camera_control(make_set_lens_payload("2".into(), 0.5));
        thread::sleep(Duration::from_millis(200));
        assert!(phone.inner.lock().unwrap().control_tx_queue.is_empty());
        // The Mac still learns the phone's lens from telemetry.
        assert_eq!(mac.snapshot_status().active_lens_id, "2");
    }

    #[test]
    fn mac_learns_the_phones_real_lenses_on_connect_and_reconnect() {
        use crate::api::FfiLensCapability;
        let (mac, phone) = paired_pair("Lenses");
        // Reported before connecting (at app start): delivered when the session comes up.
        let redmi = vec![
            FfiLensCapability {
                lens_id: "2".into(),
                label: "0.6x".into(),
                zoom_ratio: 1.0,
                is_ultra_wide: true,
                is_telephoto: false,
                supports_60fps: false,
            },
            FfiLensCapability {
                lens_id: "0".into(),
                label: "1x".into(),
                zoom_ratio: 1.0,
                is_ultra_wide: false,
                is_telephoto: false,
                supports_60fps: true,
            },
        ];
        phone.report_android_capabilities("Xiaomi".into(), "Redmi Note 13".into(), 34, redmi.clone());
        pair(&mac, &phone);
        thread::sleep(Duration::from_millis(150));
        assert_eq!(mac.peer_lens_capabilities(), redmi);

        // After a reconnect the Mac is told again (it may have restarted meanwhile).
        mac.inner.lock().unwrap().peer_lenses.clear();
        let mac_pub = mac.inner.lock().unwrap().identity.public_key_b64();
        let port = mac.inner.lock().unwrap().control_port;
        phone.disconnect_peer();
        thread::sleep(Duration::from_millis(100));
        phone
            .connect_paired_host("127.0.0.1".into(), port, mac_pub, "Phone".into())
            .unwrap();
        thread::sleep(Duration::from_millis(150));
        assert_eq!(mac.peer_lens_capabilities()[0].lens_id, "2");
    }
}
