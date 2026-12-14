# Technical Plan: Android-to-macOS Continuity Webcam (Flutter + Rust)

## 1. Architectural Philosophy: The "Triad" Pattern

Using **Flutter** and **Rust** is a strong architectural choice for this project, provided you draw clean boundaries around what each technology does best. Neither Flutter nor Rust can bypass certain OS-level hardware APIs (specifically macOS `CoreMediaIO` extensions and Android OEM camera pipelines). 

Therefore, the system is designed around three distinct layers:

1. **Flutter (UI & Application Shell):** Runs on both Android and macOS. Handles onboarding, QR pairing, lens/exposure controls, connection status, macOS menu bar popover, and the Android OLED black-out power-saving screen. **Crucial rule: Video frames NEVER pass through Dart.**
2. **Rust (`camlink-core`):** The shared high-performance engine compiled as a static/dynamic library for both Android (`.so` via NDK) and macOS (`.a`/`.xcframework`). Handles mDNS discovery, USB transport, UDP/QUIC streaming, packet fragmentation/reassembly, congestion control, end-to-end encryption, and Protobuf control signaling.
3. **Thin Native Shims (Kotlin on Android, Swift on macOS):** Minimal, OS-specific wrappers that talk directly to hardware media APIs and pass pointers/buffers straight to and from Rust with zero unnecessary copies.

```text
+---------------------------------------+          Wi-Fi (UDP/QUIC)          +-----------------------------------------+
|            ANDROID DEVICE             | <================================> |              MACBOOK (macOS)            |
|                                       |        or USB (AOA / ADB)          |                                         |
|  +---------------------------------+  |                                    |  +-----------------------------------+  |
|  |       Flutter App (Dart)        |  |                                    |  |    Flutter Companion / MenuBar    |  |
|  |  UI, Settings, OLED Blackout    |  |                                    |  |  Lens Controls, Status, Effects   |  |
|  +----------------+----------------+  |                                    |  +-----------------+-----------------+  |
|                   | FRB (Control)     |                                    |                    | FRB (Control)      |
|  +----------------v----------------+  |                                    |  +-----------------v-----------------+  |
|  |       Rust Core Engine          |  |                                    |  |         Rust Core Engine          |  |
|  |  Discovery, Crypto, Transport,  |  |                                    |  |  Discovery, Crypto, Reassembly,   |  |
|  |  Packetizer, Bitrate Control    |  |                                    |  |  Jitter Buffer, USB Host          |  |
|  +----------------^----------------+  |                                    |  +-----------------+-----------------+  |
|                   | JNI (DirectBuf)   |                                    |                    | C-ABI (NAL Units)  |
|  +----------------+----------------+  |                                    |  +-----------------v-----------------+  |
|  |     Kotlin Native Shim          |  |                                    |  |    Swift Native Shim (Host App)   |  |
|  |  Camera2 -> Surface ->          |  |                                    |  |  VideoToolbox HW Decode ->        |  |
|  |  MediaCodec (H.264/HEVC HW)     |  |                                    |  |  IOSurface CVPixelBuffer          |  |
|  +---------------------------------+  |                                    |  +-----------------+-----------------+  |
|                                       |                                    |                    | CMIO Sink Stream   |
+---------------------------------------+                                    |  +-----------------v-----------------+  |
                                                                             |  |   macOS CMIO System Extension     |  |
                                                                             |  |  Virtual Camera Device (Zoom,     |  |
                                                                             |  |  Meet, FaceTime, OBS, Safari)     |  |
                                                                             |  +-----------------------------------+  |
                                                                             +-----------------------------------------+
```

---

## 2. Monorepo & Workspace Structure

Organize the project as a single monorepo so Protobuf schemas, Rust transport crates, and Flutter UI packages stay strictly in sync.

```text
camlink/
├── rust/                          # Cargo Workspace
│   ├── Cargo.toml
│   ├── camlink-proto/             # Protobuf definitions (prost) for Control & Handshake
│   ├── camlink-transport/         # UDP/RTP packetizer, FEC, Jitter buffer, Noise crypto
│   ├── camlink-discovery/         # mDNS (mdns-sd) + USB device enumeration (nusb)
│   ├── camlink-core/              # State machine, session manager, bitrate controller
│   └── camlink-ffi/               # Exports:
│                                  #   - flutter_rust_bridge (Dart <-> Rust control API)
│                                  #   - C-ABI / JNI (Native Media <-> Rust data plane)
├── apps/
│   ├── android_app/               # Flutter Android App
│   │   ├── lib/                   # Dart UI
│   │   └── android/app/src/main/kotlin/.../
│   │       ├── CameraPipeline.kt  # Camera2 + MediaCodec hardware encoder
│   │       ├── NativeBridge.kt    # JNI zero-copy DirectByteBuffer bridge to Rust
│   │       └── StreamService.kt   # Foreground Service + WakeLock
│   └── macos_app/                 # Flutter macOS App (Menu Bar + Settings Window)
│       ├── lib/                   # Dart UI
│       └── macos/
│           ├── Runner/            # Swift Host App (VideoToolbox + CMIO Sink Client)
│           └── CameraExtension/   # Xcode Target: CMIOExtensionProvider (System Ext)
└── packages/
    └── camlink_ui/                # Shared Flutter widgets, themes, and FRB Dart bindings
```

---

## 3. Layer-by-Layer Technical Specification

### 3.1 Rust Core Engine (`rust/`)

#### Recommended Crate Stack
| Responsibility | Crate(s) | Notes |
| :--- | :--- | :--- |
| **Async Runtime** | `tokio` (multi-threaded) | Runs inside Rust; never blocks the Flutter UI or native media threads. |
| **Flutter FFI** | `flutter_rust_bridge` (v2) | Auto-generates Dart bindings for control commands, telemetry streams, and device lists. |
| **Native Media FFI** | `jni` (Android) / `cbindgen` (macOS) | Raw C-ABI / JNI functions for pushing/pulling encoded H.264/HEVC NAL units with zero serialization overhead. |
| **Discovery** | `mdns-sd` | Pure Rust mDNS/DNS-SD for advertising/browsing `_camlink._udp.local.` on Wi-Fi. |
| **USB Transport** | `nusb` (or `rusb`) | Native USB bulk-transfer communication for Android Open Accessory (AOA) mode on macOS. |
| **Encryption** | `snow` (Noise Protocol) | Lightweight, ultra-fast E2E encryption (`Noise_XX_25519_ChaChaPoly_BLAKE2s`) with QR-code key pinning. |
| **Control Schema** | `prost` | Compact binary Protobuf messages for lens switching, focus/exposure, and telemetry. |
| **Audio Codec** | `audiopus` (Phase 3) | Low-latency 48kHz Opus encoding/decoding for virtual microphone support. |

#### Data Plane vs. Control Plane Separation
* **Control Plane (Reliable):** Runs over TCP (USB) or a lightweight reliable channel / QUIC stream (Wi-Fi). Carries Protobuf messages: `StartStream`, `StopStream`, `SetLens`, `SetExposure`, `ToggleTorch`, `RequestKeyframe (PLI)`, and `DeviceTelemetry` (battery %, thermal state, FPS, RTT).
* **Media Plane (Unreliable / Low-Latency):** Runs over raw UDP (Wi-Fi) or USB Bulk Endpoints (Wired). Never blocks waiting for lost packets—if a Wi-Fi packet drops, the receiver sends a `PLI` (Picture Loss Indication) control message so Android immediately emits a fresh IDR keyframe.

---

### 3.2 Android Native Shim & Flutter App

#### Why Kotlin `Camera2` + `MediaCodec` instead of Pure Rust NDK?
While Android NDK exposes `ACameraManager` and `AMediaCodec`, OEM camera implementations (Samsung, Pixel, Xiaomi) have notorious quirks around logical multi-camera IDs, 60fps stabilization, and vendor extensions. Using Kotlin for the camera setup and handing the encoded output buffer to Rust via JNI gives you maximum device compatibility with zero performance penalty.

#### Zero-Copy Capture Pipeline
1. **Camera2 Session:** Open the selected physical/logical lens (`LENS_FACING_BACK` wide, ultra-wide, or telephoto).
2. **Encoder Surface:** Configure `MediaCodec` (`video/avc` or `video/hevc`) with `createInputSurface()`. Feed the Camera2 `CaptureRequest` directly into this hardware surface—raw YUV frames stay entirely on the GPU/ISP and never touch CPU RAM.
3. **Low-Latency Encoder Settings:**
   * `KEY_LATENCY = 1` (Android 11+ low-latency mode)
   * `KEY_MAX_B_FRAMES = 0` (**Critical:** B-frames add 66–100ms of lag)
   * `KEY_I_FRAME_INTERVAL = 2` (seconds, plus on-demand `PARAMETER_KEY_REQUEST_SYNC_FRAME` when Mac requests a PLI)
   * `KEY_BITRATE_MODE = BITRATE_MODE_CBR` (or VBR with tight peak cap, dynamically adjusted via `PARAMETER_KEY_VIDEO_BITRATE` from Rust's congestion controller)
4. **JNI Handoff:** In `MediaCodec.Callback.onOutputBufferAvailable`, pass the `ByteBuffer` (which is a direct buffer) and `BufferInfo` (timestamp, flags, size) into a Rust JNI function `nativeOnEncodedFrame(buffer, size, ptsUs, isKeyframe)`. Rust reads the memory pointer directly via `env.get_direct_buffer_address()`, encrypts, packetizes, and transmits.
5. **Foreground Service & OLED Saver:** Run the capture pipeline inside a `ForegroundService` (`foregroundServiceType="camera|microphone"`). In Flutter, provide a full-screen pure-black (`#000000`) overlay with dimmed brightness and `FLAG_KEEP_SCREEN_ON` to prevent Android from throttling the camera/network while conserving battery.

---

### 3.3 macOS Native Shim, `CMIOExtension`, & Flutter App

#### The `CMIOExtension` Sink Stream Pattern (Crucial macOS Architecture)
On macOS 12.3+, virtual cameras must be implemented as a **CoreMediaIO System Extension** (`CMIOExtensionProvider`). Because the System Extension runs in its own heavily sandboxed process separate from your Flutter app, getting video frames into it is traditionally painful.

The cleanest, Apple-recommended solution is the **CMIO Sink Stream Pattern**:
1. Inside `CameraExtension` (Swift), register **two** streams on your virtual device:
   * A **Source Stream** (`CMIOExtensionStreamDirection.source`) — This is what Zoom, Google Meet, OBS, and FaceTime read from.
   * A **Sink Stream** (`CMIOExtensionStreamDirection.sink`) — This is an internal input pipe that your Flutter/Swift Host App connects to using standard CoreMediaIO APIs (`CMIOStreamCopyBufferQueue`).
2. **Host App Decoding Pipeline (Swift + Rust):**
   * Rust receives UDP/USB packets, reassembles a complete H.264/HEVC Access Unit, and invokes a registered C-ABI callback into Swift.
   * Swift passes the NAL unit into **`VideoToolbox` (`VTDecompressionSession`)** configured for real-time hardware decoding (`kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder`).
   * `VideoToolbox` outputs an **`IOSurface`-backed `CVPixelBuffer`** (stays in Apple Silicon unified GPU memory).
   * Optional: Run a fast **Metal / CoreImage / Apple Vision** pass here for **Center Stage** (face-tracking smooth crop) or **Portrait Blur**—offloading battery drain from the Android phone to the Mac's Neural Engine/GPU!
   * Swift wraps the `CVPixelBuffer` in a `CMSampleBuffer` and enqueues it directly into the `CMIOExtension`'s **Sink Stream**.
3. The `CMIOExtension` immediately forwards the `IOSurface` reference to the **Source Stream** with zero memory copying.
4. **Auto-Wake Trigger:** When Zoom/Meet opens the Source Stream, `CMIOExtensionStreamSource.startStream()` fires. The extension notifies the Host App (via Darwin Notification / XPC), and Rust sends a wake-up command over the network/USB to start the Android camera automatically.

---

## 4. Wire Protocol & Packet Framing

To achieve sub-80ms Wi-Fi latency and sub-50ms USB latency, design a minimal binary media header (20 bytes) prepended to every UDP datagram or USB frame chunk:

```text
 0                   1                   2                   3
 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|     Magic (0xCA41)            | Version |Flags|  Stream ID    |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|                       Frame ID (u32)                          |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|     Packet Index (u16)        |     Total Packets (u16)       |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|                   Capture Timestamp (u64, us)                 |
|                                                               |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|                Encrypted Payload (<= 1180 bytes)              |
+---------------------------------------------------------------+
```

* **MTU Safety:** Keep UDP payloads $\le 1180$ bytes (total datagram $\le 1200$ bytes) to avoid IP fragmentation across Wi-Fi routers and VPNs.
* **Flags Bitmask:** `bit 0` = Keyframe (IDR), `bit 1` = SPS/PPS Config NAL, `bit 2` = Audio packet, `bit 3` = End-of-Frame.
* **Loss Recovery:** If a packet for `Frame ID = N` is missing when `Frame ID = N+1` arrives, drop incomplete frame `N` immediately (do not stall the jitter buffer) and send a `PLI` control message if `N` was a reference frame, prompting Android to emit an IDR frame within ~33ms.

---

## 5. Connection Modes & Pairing Flows

### 5.1 Wi-Fi Auto-Discovery & Pairing
1. **Discovery:** macOS Rust core advertises `_camlink._udp.local.` with TXT records (`name=MacBook Pro`, `ver=1`, `pub_hash=...`). Android browses for the service via `mdns-sd`.
2. **First-Time Pairing (Trust-on-First-Use):** macOS displays a QR code in Flutter containing its Noise static public key and local IP/port. Android scans it once; both devices persist the paired public key in secure storage (`Keychain` on macOS, `EncryptedSharedPreferences` on Android).
3. **Subsequent Connects:** Automatic mutual authentication via Noise `IK` handshake whenever both devices are on the same LAN.

### 5.2 Wired USB Mode (Zero-Lag + Charging)
Two viable strategies in Rust:
* **Phase 1 (Fastest to build): Embedded ADB Tunneling**
  * Mac app detects Android USB device and sets up `adb forward tcp:55501 tcp:55501`.
  * *Trade-off:* Requires the user to enable USB Debugging on Android (fine for MVP/power users, less seamless for general consumers).
* **Phase 2 (Consumer-Grade, No USB Debugging): Android Open Accessory (AOA 2.0)**
  * macOS Rust core (`nusb`) detects any connected Android device via USB Vendor ID, sends the AOA control transfers (`51`, `52`, `53`) with your app's manufacturer/model strings.
  * Android automatically switches into Accessory Mode and pops up a native system prompt: *"Open CamLink to handle this USB accessory?"*
  * Once approved, Android opens a `ParcelFileDescriptor` (`UsbManager.openAccessory`) and Rust streams raw frames over USB Bulk IN/OUT endpoints at up to 480 Mbps (USB 2.0) or 5 Gbps (USB 3.0) with no USB Debugging required.

---

## 6. Latency & Performance Budget

| Pipeline Stage | Target (USB Wired) | Target (5GHz Wi-Fi) | Optimization Lever |
| :--- | :---: | :---: | :--- |
| Camera2 Exposure + ISP | ~16 ms | ~16 ms | 60fps capture cadence |
| Android HW `MediaCodec` Encode | ~8 ms | ~8 ms | Zero B-frames, `KEY_LATENCY = 1` |
| Rust Packetize + Encrypt | < 1 ms | < 1 ms | `ChaCha20-Poly1305`, zero-copy JNI |
| Transport (USB / Wi-Fi) | ~2 ms | ~10–20 ms | Raw UDP / USB Bulk transfers |
| Rust Reassembly + Jitter Buffer | ~1 ms | ~8–16 ms | Adaptive 1-frame jitter buffer |
| macOS `VideoToolbox` HW Decode | ~4 ms | ~4 ms | Hardware accelerated `IOSurface` |
| `CMIOExtension` -> Zoom/Meet | ~4 ms | ~4 ms | Zero-copy Sink-to-Source forwarding |
| **Total Glass-to-Glass Latency** | **~36 ms** | **~51–69 ms** | *Imperceptible lip-sync lag (< 80ms)* |

---

## 7. Phased Implementation Roadmap

### Phase 1: Monorepo, Rust Core & Loopback Harness (Weeks 1–2)
* **Deliverables:**
  * Initialize Cargo workspace (`camlink-proto`, `camlink-transport`, `camlink-ffi`) and Flutter apps (`android_app`, `macos_app`).
  * Set up `flutter_rust_bridge` v2 codegen pipeline.
  * Build a CLI test harness in Rust that streams a synthetic H.264 Annex-B file over local UDP, verifies packetization, Noise encryption, and loss recovery.

### Phase 2: macOS Virtual Camera & Hardware Decoder (Weeks 3–4)
* **Deliverables:**
  * Add `CameraExtension` target (`CMIOExtensionProvider`) to `macos_app` Xcode project with both **Source** and **Sink** streams.
  * Implement Swift `VideoToolbox` decoder receiving H.264 NAL units from Rust via C-ABI and pushing `CVPixelBuffer`s into the Sink Stream.
  * Verify virtual camera renders live video in QuickTime, Photo Booth, Chrome (Google Meet), and Zoom.
  * Build the macOS Flutter Menu Bar UI (`tray_manager` / `window_manager`).

### Phase 3: Android Camera Pipeline & Wired USB MVP (Weeks 5–6)
* **Deliverables:**
  * Implement Kotlin `Camera2` + `MediaCodec` H.264 encoder with zero-B-frame configuration.
  * Implement JNI zero-copy bridge pushing encoded frames to Rust.
  * Connect Android to Mac over USB (`adb forward` initially) and achieve stable 1080p @ 30/60fps streaming.
  * Build Flutter Android UI with live preview, lens picker, and OLED black-out mode.

### Phase 4: Wireless Discovery, Adaptive Bitrate & AOA USB (Weeks 7–9)
* **Deliverables:**
  * Integrate `mdns-sd` for automatic Wi-Fi discovery and QR-code Noise pairing.
  * Implement adaptive bitrate controller in Rust (monitors packet loss & RTT, instructs Android `MediaCodec` to scale between 2 Mbps and 12 Mbps).
  * Upgrade USB transport to native **Android Open Accessory (AOA)** via `nusb` so users no longer need USB Debugging.

### Phase 5: Continuity Magic & Virtual Audio (Weeks 10–12)
* **Deliverables:**
  * **Auto-Wake / Auto-Sleep:** Wire `CMIOExtension`'s `startStream`/`stopStream` callbacks to wake/sleep the Android camera sensor automatically.
  * **Mac-Side AI Effects:** Add optional Apple Vision face-tracking (**Center Stage**) and CoreImage **Studio Light / Portrait Blur** in the macOS Swift pipeline.
  * **Virtual Microphone:** Add a macOS `AudioServerPlugIn` + Android `AudioRecord` -> Rust Opus stream for 48kHz audio.

### Phase 6: Signing, Notarization & Distribution (Weeks 13–14)
* **Deliverables:**
  * Obtain Apple Developer ID + `com.apple.developer.system-extension.install` entitlement.
  * Automate macOS `.dmg`/`.pkg` signing and notarization via GitHub Actions.
  * Build a guided macOS onboarding flow for enabling the System Extension in *System Settings → Login Items & Extensions*.

---

## 8. Key Technical Risks & Mitigations

1. **Risk: Pushing video frames through Flutter/Dart causes GC pauses and high CPU.**
   * *Mitigation:* Enforce a strict architectural rule: Dart only ever handles lightweight control JSON/Protobuf structs and UI state. All video bytes travel `Kotlin -> Rust -> Socket -> Rust -> Swift -> CMIOExtension`.
2. **Risk: macOS App Sandbox blocks `nusb` / USB AOA or System Extension installation.**
   * *Mitigation:* Distribute the macOS app outside the Mac App Store using **Developer ID Signing + Notarization + Hardened Runtime** (standard for tools like OBS, Camo, and Raycast). Ensure the `com.apple.security.device.usb` entitlement is enabled.
3. **Risk: Android kills the background camera stream when the user locks the phone.**
   * *Mitigation:* Never let the device actually sleep while streaming—use a `ForegroundService`, `PARTIAL_WAKE_LOCK`, and a Flutter OLED black-screen overlay with dimmed screen brightness and disabled touch-accidents (tap-and-hold to unlock UI).
4. **Risk: Fragmented Android `MediaCodec` quirks (SPS/PPS headers missing on keyframes).**
   * *Mitigation:* Cache the `BUFFER_FLAG_CODEC_CONFIG` (SPS/PPS) NAL units in Kotlin/Rust when the encoder initializes, and automatically prepend them to every IDR keyframe sent over the wire so the macOS `VideoToolbox` decoder can recover instantly at any time.