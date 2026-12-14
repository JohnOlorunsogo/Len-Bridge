//! Kalman / EWMA Minimum-Delay & Clock-Skew Estimator mapping Android `SENSOR_TIMESTAMP`
//! smoothly onto macOS `CMClockGetHostTimeClock()` (`mach_absolute_time()` nanoseconds).
//!
//! Why this is essential:
//! FaceTime, WebRTC (Chrome/Meet), and Zoom validate `CMSampleBuffer` presentation timestamps
//! against `CMClockGetHostTimeClock()`. Stamping raw Android boot timestamps causes 100% frame
//! rejection, while stamping raw packet arrival timestamps injects Wi-Fi jitter (`4–20 ms`)
//! directly into frame pacing.
//!
//! Our 2-state estimator tracks:
//! 1. **Crystal skew ratio `alpha`** (`~1.0 +/- 300 ppm`) via recursive EWMA / Kalman gain on
//!    minimum-delay envelope anchor points.
//! 2. **Minimum one-way clock offset `offset_ns`** via a 24-sample sliding minimum filter so
//!    Wi-Fi queueing bursts and Micro-NACK retransmits NEVER perturb mapped frame timestamps!

use std::collections::VecDeque;

/// Number of recent delay samples retained in the sliding minimum-delay envelope filter.
const MIN_DELAY_WINDOW_LEN: usize = 24;

/// Maximum plausible quartz crystal skew (`+/- 500 ppm`).
const MAX_CRYSTAL_SKEW_PPM: f64 = 500.0;

#[derive(Debug, Clone, Copy)]
struct DelayObservation {
    android_pts_ns: i128,
    raw_offset_ns: i128, // mac_arrival_ns - alpha * android_pts_ns
}

/// Smooth, outlier-resistant clock domain mapper from Android sensor timestamps (`us` or `ns`)
/// to macOS `CMClockGetHostTimeClock()` nanoseconds.
#[derive(Debug, Clone)]
pub struct KalmanClockSynchronizer {
    initialized: bool,
    base_android_ns: i128,
    base_mac_ns: i128,
    /// Estimated clock frequency ratio `d(mac_ns) / d(android_ns)` (`1.0` = identical crystals).
    alpha: f64,
    /// Smoothed minimum offset relative to `(base_android_ns, base_mac_ns)`.
    offset_rel_ns: f64,
    /// Innovation variance estimate (`P` in 1D Kalman offset tracking).
    error_cov: f64,
    /// Fixed playback safety cushion added so mapped PTS sits comfortably at presentation time.
    playout_cushion_ns: i64,
    /// Last mapped macOS PTS to enforce strict monotonicity required by `CMIOExtension`.
    last_mapped_mac_ns: Option<u64>,
    window: VecDeque<DelayObservation>,
    anchor_obs: Option<(i128, i128)>,
}

impl Default for KalmanClockSynchronizer {
    fn default() -> Self {
        Self::new(4_000_000) // 4 ms default presentation cushion
    }
}

impl KalmanClockSynchronizer {
    /// Creates a new synchronizer with `playout_cushion_ns` added to the minimum-delay baseline.
    pub fn new(playout_cushion_ns: i64) -> Self {
        Self {
            initialized: false,
            base_android_ns: 0,
            base_mac_ns: 0,
            alpha: 1.0,
            offset_rel_ns: 0.0,
            error_cov: 1.0e12,
            playout_cushion_ns,
            last_mapped_mac_ns: None,
            window: VecDeque::with_capacity(MIN_DELAY_WINDOW_LEN),
            anchor_obs: None,
        }
    }

    /// Resets clock state completely for a brand-new session.
    pub fn reset(&mut self) {
        self.reset_for_discontinuity();
        self.last_mapped_mac_ns = None;
    }

    /// Resets skew/offset estimation on a mid-stream `clock_discontinuity` (e.g., USB <-> Wi-Fi
    /// handover or camera device re-open) while preserving `last_mapped_mac_ns` so
    /// `CMIOExtension` / `VideoToolbox` presentation timestamps remain strictly monotonic even
    /// when propagation delay drops suddenly (such as Wi-Fi -> USB handover).
    pub fn reset_for_discontinuity(&mut self) {
        self.initialized = false;
        self.alpha = 1.0;
        self.offset_rel_ns = 0.0;
        self.error_cov = 1.0e12;
        self.window.clear();
        self.anchor_obs = None;
    }

    /// Returns the estimated crystal skew in parts-per-million (`ppm`).
    pub fn estimated_skew_ppm(&self) -> f64 {
        (self.alpha - 1.0) * 1_000_000.0
    }

    /// Updates clock-skew and offset estimates from an explicit bidirectional `ClockPing`/`ClockPong`
    /// exchange (`mac_send_ns`, `android_recv_ns`, `android_send_ns`, `mac_recv_ns`).
    pub fn observe_ping_pong(
        &mut self,
        mac_send_ns: u64,
        android_recv_ns: u64,
        android_send_ns: u64,
        mac_recv_ns: u64,
    ) {
        let rtt_ns = mac_recv_ns.saturating_sub(mac_send_ns);
        let android_turnaround = android_send_ns.saturating_sub(android_recv_ns);
        let one_way_ns = rtt_ns.saturating_sub(android_turnaround) / 2;
        let est_mac_at_android_recv = mac_send_ns.saturating_add(one_way_ns);
        self.observe_one_way_packet(android_recv_ns, est_mac_at_android_recv);
    }

    /// Observes the arrival of a first-attempt packet (do NOT feed NACK retransmits here; feed
    /// original packet arrivals) with `android_pts_ns` at `mac_arrival_ns`.
    pub fn observe_one_way_packet(&mut self, android_pts_ns: u64, mac_arrival_ns: u64) {
        let a_ns = android_pts_ns as i128;
        let m_ns = mac_arrival_ns as i128;

        if !self.initialized {
            self.initialized = true;
            self.base_android_ns = a_ns;
            self.base_mac_ns = m_ns;
            self.alpha = 1.0;
            self.offset_rel_ns = 0.0;
            self.error_cov = 1.0e10;
            self.anchor_obs = Some((0, 0));
            self.window.push_back(DelayObservation {
                android_pts_ns: 0,
                raw_offset_ns: 0,
            });
            return;
        }

        let rel_a = a_ns - self.base_android_ns;
        let rel_m = m_ns - self.base_mac_ns;
        if rel_a <= 0 {
            return;
        }

        let raw_unskewed_offset = rel_m - rel_a;
        if self.window.len() >= MIN_DELAY_WINDOW_LEN {
            self.window.pop_front();
        }
        self.window.push_back(DelayObservation {
            android_pts_ns: rel_a,
            raw_offset_ns: raw_unskewed_offset,
        });

        // Pick the minimum-delay observation in the window (immune to Wi-Fi queueing spikes!).
        let min_obs = self
            .window
            .iter()
            .copied()
            .min_by_key(|o| o.raw_offset_ns - (((self.alpha - 1.0) * (o.android_pts_ns as f64)) as i128))
            .unwrap();

        // Update crystal skew `alpha` over baselines >= 250 ms between clean minimum-delay anchors.
        if let Some((anch_a, anch_off)) = self.anchor_obs {
            let dt_a = min_obs.android_pts_ns - anch_a;
            if dt_a >= 250_000_000 {
                let doff = min_obs.raw_offset_ns - anch_off;
                let measured_skew = (doff as f64) / (dt_a as f64);
                let max_skew = MAX_CRYSTAL_SKEW_PPM * 1.0e-6;
                let clamped_alpha = 1.0 + measured_skew.clamp(-max_skew, max_skew);
                self.alpha = 0.85 * self.alpha + 0.15 * clamped_alpha;
                self.anchor_obs = Some((min_obs.android_pts_ns, min_obs.raw_offset_ns));
            }
        } else {
            self.anchor_obs = Some((min_obs.android_pts_ns, min_obs.raw_offset_ns));
        }

        // 1D Kalman update on residual offset relative to current skew line:
        let meas_residual =
            (min_obs.raw_offset_ns as f64) - (self.alpha - 1.0) * (min_obs.android_pts_ns as f64);
        let process_noise_q = 2.5e7;      // ~5 us std process drift per step
        let measurement_noise_r = 2.5e9;  // ~50 us std min-envelope noise
        let p_pred = self.error_cov + process_noise_q;
        let kalman_gain = p_pred / (p_pred + measurement_noise_r);
        self.offset_rel_ns += kalman_gain * (meas_residual - self.offset_rel_ns);
        self.error_cov = (1.0 - kalman_gain) * p_pred;
    }

    /// Maps an Android capture timestamp (`capture_pts_us` in microseconds) onto a monotonic
    /// macOS `CMClockGetHostTimeClock()` timestamp in nanoseconds.
    pub fn map_capture_pts_us_to_mac_ns(
        &mut self,
        capture_pts_us: u64,
        fallback_mac_now_ns: u64,
        discontinuity: bool,
    ) -> u64 {
        if discontinuity {
            self.reset_for_discontinuity();
        }
        let android_ns = (capture_pts_us as u128).saturating_mul(1_000) as u64;
        if !self.initialized {
            self.observe_one_way_packet(android_ns, fallback_mac_now_ns);
        }

        let rel_a = (android_ns as i128) - self.base_android_ns;
        let predicted_rel_m =
            (self.alpha * (rel_a as f64)) + self.offset_rel_ns + (self.playout_cushion_ns as f64);
        let raw_mac_ns = ((self.base_mac_ns as f64) + predicted_rel_m).max(0.0) as u64;

        // Guarantee strict monotonicity (+1 us minimum step) for CMIOExtension / VideoToolbox.
        let monotonic_ns = match self.last_mapped_mac_ns {
            Some(prev) if raw_mac_ns <= prev => prev.saturating_add(1_000),
            _ => raw_mac_ns,
        };
        self.last_mapped_mac_ns = Some(monotonic_ns);
        monotonic_ns
    }
}
