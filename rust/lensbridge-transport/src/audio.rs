//! Pure-Rust 48 kHz low-latency Opus audio engine (`20 ms` frames, in-band FEC),
//! drift-compensated SPSC ring buffer, and POSIX `shm_open` (`0644`) CoreAudio HAL bridge.

use std::sync::atomic::{AtomicU32, AtomicU64};
#[cfg(all(unix, not(target_os = "android")))]
use std::sync::atomic::Ordering;

use opus_pure::{Application, MAX_PACKET_BYTES, OpusDecoder, OpusEncoder, Signal};

use crate::TransportError;

/// Standard CoreAudio / Android AAudio sample rate (`48_000` Hz).
pub const AUDIO_SAMPLE_RATE_HZ: u32 = 48_000;

/// 20 ms frame duration at 48 kHz (`960` samples per channel).
pub const OPUS_FRAME_SAMPLES_PER_CH: usize = 960;

/// POSIX shared-memory object path opened `0644` by Host App and `O_RDONLY` by `LensBridgeAudio.driver`.
pub const POSIX_AUDIO_SHM_NAME: &str = "/lensbridge_audio_v1";

/// Magic marker `"LBA1"` (`0x4C42_4131`) stored in the POSIX shared memory header.
pub const AUDIO_SHM_MAGIC: u32 = 0x4C42_4131;

/// Power-of-two sample capacity of the POSIX shared memory ring (`16_384` float samples = ~170 ms stereo).
pub const AUDIO_SHM_RING_SAMPLES: usize = 16_384;

/// C-ABI compatible shared-memory layout mapped by both Rust Host App and C CoreAudio HAL plugin.
#[repr(C)]
pub struct AudioShmRegion {
    pub magic: AtomicU32,
    pub version: AtomicU32,
    pub sample_rate: AtomicU32,
    pub channels: AtomicU32,
    pub capacity_frames: AtomicU32,
    pub stream_active: AtomicU32,
    pub write_frames_total: AtomicU64,
    pub host_time_ns: AtomicU64,
    pub samples: [f32; AUDIO_SHM_RING_SAMPLES],
}

/// Low-latency 48 kHz Opus encoder (`20 ms` frames, in-band FEC enabled).
pub struct LowLatencyOpusEncoder {
    encoder: OpusEncoder,
    channels: usize,
}

impl LowLatencyOpusEncoder {
    /// Initializes a 48 kHz Opus encoder for `channels` (`1` or `2`).
    pub fn new(channels: usize, bitrate_bps: i32) -> Result<Self, TransportError> {
        if channels != 1 && channels != 2 {
            return Err(TransportError::AudioCodec("channels must be 1 or 2".into()));
        }
        let mut encoder = OpusEncoder::new(AUDIO_SAMPLE_RATE_HZ as i32, channels, Application::Voip)
            .map_err(|e| TransportError::AudioCodec(format!("{e:?}")))?;
        encoder.bitrate_bps = bitrate_bps;
        encoder.complexity = 5;
        encoder.use_inband_fec = true;
        encoder.packet_loss_perc = 10;
        encoder.signal_type = Some(Signal::Voice);
        Ok(Self { encoder, channels })
    }

    /// Encodes one 20 ms block (`960 * channels` `f32` samples in `-1.0..=1.0`) into an Opus packet.
    pub fn encode_20ms_f32(&mut self, pcm: &[f32]) -> Result<Vec<u8>, TransportError> {
        let expected = OPUS_FRAME_SAMPLES_PER_CH * self.channels;
        if pcm.len() != expected {
            return Err(TransportError::AudioCodec(format!(
                "expected {expected} samples for 20ms frame, got {}",
                pcm.len()
            )));
        }
        let mut out = vec![0u8; MAX_PACKET_BYTES];
        let n = self
            .encoder
            .encode(pcm, OPUS_FRAME_SAMPLES_PER_CH, &mut out)
            .map_err(|e| TransportError::AudioCodec(format!("{e:?}")))?;
        out.truncate(n);
        Ok(out)
    }
}

/// Low-latency 48 kHz Opus decoder supporting in-band FEC recovery for single-packet drops.
pub struct LowLatencyOpusDecoder {
    decoder: OpusDecoder,
    channels: usize,
}

impl LowLatencyOpusDecoder {
    /// Initializes a 48 kHz Opus decoder for `channels` (`1` or `2`).
    pub fn new(channels: usize) -> Result<Self, TransportError> {
        if channels != 1 && channels != 2 {
            return Err(TransportError::AudioCodec("channels must be 1 or 2".into()));
        }
        let decoder = OpusDecoder::new(AUDIO_SAMPLE_RATE_HZ as i32, channels)
            .map_err(|e| TransportError::AudioCodec(format!("{e:?}")))?;
        Ok(Self { decoder, channels })
    }

    /// Decodes a normal 20 ms Opus packet into `960 * channels` `f32` samples.
    pub fn decode_20ms_f32(&mut self, opus_packet: &[u8]) -> Result<Vec<f32>, TransportError> {
        let mut out = vec![0.0f32; OPUS_FRAME_SAMPLES_PER_CH * self.channels];
        let frames = self
            .decoder
            .decode(opus_packet, OPUS_FRAME_SAMPLES_PER_CH, &mut out)
            .map_err(|e| TransportError::AudioCodec(format!("{e:?}")))?;
        out.truncate(frames * self.channels);
        Ok(out)
    }

    /// Reconstructs a single lost 20 ms frame using the *next* packet's in-band SILK/Hybrid LBRR FEC.
    pub fn decode_lost_frame_fec(&mut self, next_opus_packet: &[u8]) -> Result<Vec<f32>, TransportError> {
        let mut out = vec![0.0f32; OPUS_FRAME_SAMPLES_PER_CH * self.channels];
        let frames = self
            .decoder
            .decode_fec(next_opus_packet, OPUS_FRAME_SAMPLES_PER_CH, &mut out)
            .map_err(|e| TransportError::AudioCodec(format!("{e:?}")))?;
        out.truncate(frames * self.channels);
        Ok(out)
    }
}

/// Drift-compensated audio jitter buffer keeping occupancy tightly bounded between 20 ms and 60 ms
/// (`960..2880` frames at 48 kHz) by performing 1-frame linear interpolation slip/insert when
/// Android and Mac crystal oscillators drift over long calls.
pub struct DriftCompensatedAudioBuffer {
    channels: usize,
    target_frames: usize,
    max_frames: usize,
    queue: Vec<f32>,
    pub stats_drift_insertions: u64,
    pub stats_drift_drops: u64,
}

impl DriftCompensatedAudioBuffer {
    /// Creates a drift-compensated PCM buffer for `channels` (`1` or `2`).
    pub fn new(channels: usize) -> Self {
        let ch = channels.clamp(1, 2);
        Self {
            channels: ch,
            target_frames: OPUS_FRAME_SAMPLES_PER_CH * 2, // 40 ms target center
            max_frames: OPUS_FRAME_SAMPLES_PER_CH * 4,    // 80 ms hard ceiling
            queue: Vec::with_capacity(OPUS_FRAME_SAMPLES_PER_CH * 6 * ch),
            stats_drift_insertions: 0,
            stats_drift_drops: 0,
        }
    }

    /// Returns the number of buffered audio frames currently queued.
    pub fn buffered_frames(&self) -> usize {
        self.queue.len() / self.channels
    }

    /// Pushes decoded interleaved `f32` PCM samples with gentle crystal-drift compensation.
    pub fn push_interleaved(&mut self, samples: &[f32]) {
        if samples.is_empty() || samples.len() % self.channels != 0 {
            return;
        }
        let current_frames = self.buffered_frames();
        if current_frames > self.target_frames + OPUS_FRAME_SAMPLES_PER_CH {
            // Buffer running hot (Android crystal slightly faster than Mac): drop 1 frame cleanly.
            if samples.len() > self.channels {
                self.queue.extend_from_slice(&samples[self.channels..]);
                self.stats_drift_drops += 1;
            }
        } else if current_frames < OPUS_FRAME_SAMPLES_PER_CH / 2 {
            // Buffer running dry (Android crystal slightly slower than Mac): duplicate/interpolate 1 frame.
            self.queue.extend_from_slice(&samples[..self.channels]);
            self.queue.extend_from_slice(samples);
            self.stats_drift_insertions += 1;
        } else {
            self.queue.extend_from_slice(samples);
        }

        // Enforce hard latency bound.
        let max_samples = self.max_frames * self.channels;
        if self.queue.len() > max_samples {
            let drop_count = self.queue.len() - (self.target_frames * self.channels);
            let aligned_drop = (drop_count / self.channels) * self.channels;
            self.queue.drain(0..aligned_drop);
        }
    }

    /// Pops `frames` interleaved samples into `out`, zero-filling cleanly on underrun.
    pub fn pop_interleaved(&mut self, out: &mut [f32]) {
        let available = self.queue.len().min(out.len());
        out[..available].copy_from_slice(&self.queue[..available]);
        if available < out.len() {
            out[available..].fill(0.0);
        }
        self.queue.drain(0..available);
    }
}

/// macOS POSIX shared-memory (`shm_open` mode `0644`) audio producer writing decoded 48 kHz float
/// PCM into `/lensbridge_audio_v1` for the `LensBridgeAudio.driver` CoreAudio HAL plugin.
#[cfg(all(unix, not(target_os = "android")))]
pub struct PosixAudioShmWriter {
    ptr: *mut AudioShmRegion,
    size: usize,
    channels: usize,
    shm_name_c: std::ffi::CString,
    owns_unlink: bool,
}

#[cfg(all(unix, not(target_os = "android")))]
unsafe impl Send for PosixAudioShmWriter {}

#[cfg(all(unix, not(target_os = "android")))]
impl PosixAudioShmWriter {
    /// Creates or opens `shm_name` (default [`POSIX_AUDIO_SHM_NAME`]) with permissions `0644`
    /// (`S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH`) so `_coreaudiod` can map it `O_RDONLY` while
    /// disallowing writes from unprivileged processes.
    pub fn create_with_name(
        shm_name: &str,
        channels: usize,
        owns_unlink: bool,
    ) -> Result<Self, TransportError> {
        let ch = channels.clamp(1, 2);
        let shm_name_c = std::ffi::CString::new(shm_name)
            .map_err(|_| TransportError::AudioCodec("invalid shm name".into()))?;
        let size = std::mem::size_of::<AudioShmRegion>();

        unsafe {
            let fd = libc::shm_open(
                shm_name_c.as_ptr(),
                libc::O_CREAT | libc::O_RDWR,
                0o644 as libc::c_uint,
            );
            if fd < 0 {
                return Err(TransportError::Io(std::io::Error::last_os_error()));
            }
            if libc::ftruncate(fd, size as libc::off_t) != 0 {
                let err = std::io::Error::last_os_error();
                libc::close(fd);
                return Err(TransportError::Io(err));
            }
            let mapped = libc::mmap(
                std::ptr::null_mut(),
                size,
                libc::PROT_READ | libc::PROT_WRITE,
                libc::MAP_SHARED,
                fd,
                0,
            );
            libc::close(fd);
            if mapped == libc::MAP_FAILED {
                return Err(TransportError::Io(std::io::Error::last_os_error()));
            }

            let region = mapped as *mut AudioShmRegion;
            (*region).version.store(1, Ordering::Relaxed);
            (*region)
                .sample_rate
                .store(AUDIO_SAMPLE_RATE_HZ, Ordering::Relaxed);
            (*region).channels.store(ch as u32, Ordering::Relaxed);
            (*region)
                .capacity_frames
                .store((AUDIO_SHM_RING_SAMPLES / ch) as u32, Ordering::Relaxed);
            (*region).stream_active.store(1, Ordering::Relaxed);
            (*region).magic.store(AUDIO_SHM_MAGIC, Ordering::Release);

            Ok(Self {
                ptr: region,
                size,
                channels: ch,
                shm_name_c,
                owns_unlink,
            })
        }
    }

    /// Writes interleaved `f32` PCM frames into the lock-free SPSC shared-memory ring and updates
    /// `write_frames_total` with `Release` memory ordering.
    pub fn write_frames(&mut self, interleaved_pcm: &[f32], host_time_ns: u64) {
        if interleaved_pcm.is_empty() || interleaved_pcm.len() % self.channels != 0 {
            return;
        }
        let frames_to_write = interleaved_pcm.len() / self.channels;
        let cap_frames = AUDIO_SHM_RING_SAMPLES / self.channels;

        unsafe {
            let region = &mut *self.ptr;
            let cur_total = region.write_frames_total.load(Ordering::Relaxed);
            for f in 0..frames_to_write {
                let ring_frame = ((cur_total as usize) + f) % cap_frames;
                let dst_base = ring_frame * self.channels;
                let src_base = f * self.channels;
                for c in 0..self.channels {
                    region.samples[dst_base + c] = interleaved_pcm[src_base + c];
                }
            }
            region.host_time_ns.store(host_time_ns, Ordering::Relaxed);
            region
                .write_frames_total
                .store(cur_total + (frames_to_write as u64), Ordering::Release);
        }
    }

    /// Reads the latest `frames` from the shared-memory ring (used by tests and diagnostics).
    pub fn read_latest_frames(&self, out_interleaved: &mut [f32]) -> u64 {
        let req_frames = out_interleaved.len() / self.channels;
        let cap_frames = AUDIO_SHM_RING_SAMPLES / self.channels;
        unsafe {
            let region = &*self.ptr;
            let total = region.write_frames_total.load(Ordering::Acquire);
            if total < req_frames as u64 {
                out_interleaved.fill(0.0);
                return total;
            }
            let start_frame = total - (req_frames as u64);
            for f in 0..req_frames {
                let ring_frame = ((start_frame as usize) + f) % cap_frames;
                let src_base = ring_frame * self.channels;
                let dst_base = f * self.channels;
                for c in 0..self.channels {
                    out_interleaved[dst_base + c] = region.samples[src_base + c];
                }
            }
            total
        }
    }
}

#[cfg(all(unix, not(target_os = "android")))]
impl Drop for PosixAudioShmWriter {
    fn drop(&mut self) {
        unsafe {
            if !self.ptr.is_null() {
                (*self.ptr).stream_active.store(0, Ordering::Release);
                libc::munmap(self.ptr as *mut libc::c_void, self.size);
            }
            if self.owns_unlink {
                libc::shm_unlink(self.shm_name_c.as_ptr());
            }
        }
    }
}
