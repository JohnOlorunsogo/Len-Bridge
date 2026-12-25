package com.tekskillz.lensbridge

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Rect
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CaptureRequest
import android.hardware.camera2.params.OutputConfiguration
import android.hardware.camera2.params.SessionConfiguration
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaFormat
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.os.SystemClock
import android.util.Log
import android.util.Range
import android.view.OrientationEventListener
import android.view.Surface
import java.nio.ByteBuffer
import java.util.concurrent.Executors
import kotlin.math.hypot
import kotlin.math.roundToInt

/**
 * Descriptor of an optical camera preset discovered on Samsung Galaxy, Xiaomi/Redmi,
 * Google Pixel, or other Camera2 devices.
 */
data class DiscoveredOpticalLens(
    val cameraId: String,
    val label: String,
    val zoomRatio: Float,
    val isUltraWide: Boolean,
    val isTelephoto: Boolean,
    val supports60Fps: Boolean,
) {
    fun toMap(): Map<String, Any> = mapOf(
        "lensId" to cameraId,
        "label" to label,
        "zoomRatio" to zoomRatio.toDouble(),
        "isUltraWide" to isUltraWide,
        "isTelephoto" to isTelephoto,
        "supports60Fps" to supports60Fps,
    )
}

/**
 * Zero-copy `Camera2` (`TEMPLATE_RECORD`) -> GPU `MediaCodec.createInputSurface()`
 * hardware HEVC / H.264 encoder pipeline with:
 * - Samsung logical multi-camera seamless `CONTROL_ZOOM_RATIO` (`0.5x .. 10x`)
 * - Xiaomi/Redmi separate rear auxiliary camera ID re-session fallback
 * - Zero B-frames (`KEY_MAX_B_FRAMES = 0`) and `KEY_LATENCY = 1`
 * - Offset-safe synchronous JNI delivery (`NativeMediaBridge.nativeOnEncodedFrame`)
 * - Dynamic Impeller preview surface detachment when OLED Blackout Mode engages.
 */
class CameraEncoderPipeline(private val context: Context) {
    companion object {
        private const val TAG = "LensBridgeCam2"
    }

    private val cameraManager =
        context.getSystemService(Context.CAMERA_SERVICE) as CameraManager

    private var cameraThread: HandlerThread? = null
    private var cameraHandler: Handler? = null
    private var encoderThread: HandlerThread? = null
    private var encoderHandler: Handler? = null

    private var cameraDevice: CameraDevice? = null
    private var captureSession: CameraCaptureSession? = null
    private var mediaCodec: MediaCodec? = null
    private var encoderInputSurface: Surface? = null
    private var previewSurface: Surface? = null

    private var activeCameraId: String = "0"
    private var activeWidth: Int = 1920
    private var activeHeight: Int = 1080
    private var activeFps: Int = 60
    private var activeBitrateKbps: Int = 12_000
    private var preferHevc: Boolean = true
    private var usingHevc: Boolean = true
    private var activeZoomRatio: Float = 1.0f
    private var activeEvOffset: Float = 0.0f
    private var torchEnabled: Boolean = false
    private var oledBlackoutActive: Boolean = false
    private var streaming: Boolean = false
    private var streamingDesired: Boolean = false
    private var openRetryCount: Int = 0

    // Read on the encoder thread for every frame; written by the orientation sensor callback.
    @Volatile private var deviceOrientationDeg: Int = 0
    @Volatile private var activeSensorOrientationDeg: Int = 90
    @Volatile private var activeFrontFacing: Boolean = false
    @Volatile private var orientationLock: CaptureOrientation.Lock = CaptureOrientation.Lock.AUTO
    @Volatile private var extraQuarterTurns: Int = 0
    @Volatile private var timestampSourceRealtime: Boolean = false
    @Volatile private var lastOutputPtsNs: Long = 0L

    private val orientationListener =
        object : OrientationEventListener(context) {
            override fun onOrientationChanged(orientation: Int) {
                deviceOrientationDeg =
                    CaptureOrientation.snapDeviceOrientation(orientation, deviceOrientationDeg)
            }
        }

    /**
     * Attaches or updates the Flutter Impeller `TextureRegistry.SurfaceProducer`
     * preview surface. When [oledBlackoutActive] is true, the preview surface is
     * intentionally excluded from `setRepeatingRequest` to save GPU & OLED power.
     */
    fun setPreviewSurface(surface: Surface?) {
        previewSurface = surface
        if (streaming) {
            rebuildRepeatingCaptureRequest()
        }
    }

    /**
     * Enumerates optical rear lenses across logical multi-camera devices (Samsung
     * Galaxy S/Z/A series) and multi-ID physical rear setups (Xiaomi / Redmi Note).
     */
    fun discoverOpticalLenses(): List<DiscoveredOpticalLens> {
        val presets = mutableListOf<DiscoveredOpticalLens>()
        var primaryRearId: String? = null
        var minLogicalZoom = 1.0f
        var maxLogicalZoom = 1.0f
        val standaloneUltraWideIds = mutableListOf<String>()
        val standaloneTelephotoIds = mutableListOf<String>()

        for (id in cameraManager.cameraIdList) {
            val chars = try {
                cameraManager.getCameraCharacteristics(id)
            } catch (_: Exception) {
                continue
            }
            val facing = chars.get(CameraCharacteristics.LENS_FACING)
            if (facing != CameraCharacteristics.LENS_FACING_BACK) {
                continue
            }

            if (primaryRearId == null) {
                primaryRearId = id
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    val zoomRange = chars.get(CameraCharacteristics.CONTROL_ZOOM_RATIO_RANGE)
                    if (zoomRange != null) {
                        minLogicalZoom = zoomRange.lower
                        maxLogicalZoom = zoomRange.upper
                    }
                }
            } else {
                val eq35mm = compute35mmEquivalentFocalMm(chars)
                if (eq35mm in 10.0..20.5) {
                    standaloneUltraWideIds.add(id)
                } else if (eq35mm >= 46.0) {
                    standaloneTelephotoIds.add(id)
                }
            }
        }

        val baseId = primaryRearId ?: "0"
        val base60 = supports60Fps(baseId)

        // 0.5x Ultra-Wide: prefer logical zoom (< 0.75x on Samsung), fallback to Redmi standalone ID.
        if (minLogicalZoom <= 0.75f) {
            presets.add(
                DiscoveredOpticalLens(
                    cameraId = baseId,
                    label = "0.5x",
                    zoomRatio = maxOf(0.5f, minLogicalZoom),
                    isUltraWide = true,
                    isTelephoto = false,
                    supports60Fps = base60,
                )
            )
        } else if (standaloneUltraWideIds.isNotEmpty()) {
            val uwId = standaloneUltraWideIds.first()
            presets.add(
                DiscoveredOpticalLens(
                    cameraId = uwId,
                    label = "0.5x",
                    zoomRatio = 1.0f,
                    isUltraWide = true,
                    isTelephoto = false,
                    supports60Fps = supports60Fps(uwId),
                )
            )
        } else {
            presets.add(
                DiscoveredOpticalLens(
                    cameraId = baseId,
                    label = "0.5x",
                    zoomRatio = 0.5f,
                    isUltraWide = true,
                    isTelephoto = false,
                    supports60Fps = base60,
                )
            )
        }

        // 1x Primary Wide lens
        presets.add(
            DiscoveredOpticalLens(
                cameraId = baseId,
                label = "1x",
                zoomRatio = 1.0f,
                isUltraWide = false,
                isTelephoto = false,
                supports60Fps = base60,
            )
        )

        // 2x Optical / In-Sensor Crop preset
        if (maxLogicalZoom >= 2.0f) {
            presets.add(
                DiscoveredOpticalLens(
                    cameraId = baseId,
                    label = "2x",
                    zoomRatio = 2.0f,
                    isUltraWide = false,
                    isTelephoto = true,
                    supports60Fps = base60,
                )
            )
        }

        // 3x Telephoto: standalone ID if logical doesn't cover telephoto, or logical 3x
        if (standaloneTelephotoIds.isNotEmpty() && maxLogicalZoom < 3.0f) {
            val teleId = standaloneTelephotoIds.first()
            presets.add(
                DiscoveredOpticalLens(
                    cameraId = teleId,
                    label = "3x",
                    zoomRatio = 1.0f,
                    isUltraWide = false,
                    isTelephoto = true,
                    supports60Fps = supports60Fps(teleId),
                )
            )
        } else if (maxLogicalZoom >= 3.0f) {
            presets.add(
                DiscoveredOpticalLens(
                    cameraId = baseId,
                    label = "3x",
                    zoomRatio = 3.0f,
                    isUltraWide = false,
                    isTelephoto = true,
                    supports60Fps = base60,
                )
            )
        }

        return presets
    }

    @SuppressLint("MissingPermission")
    fun startOrReconfigure(
        width: Int,
        height: Int,
        fps: Int,
        bitrateKbps: Int,
        useHevc: Boolean,
        cameraId: String,
        zoomRatio: Float,
    ) {
        val targetCamId = resolveValidRearCameraId(cameraId)
        val geometryChanged =
            !streaming ||
                width != activeWidth ||
                height != activeHeight ||
                fps != activeFps ||
                useHevc != preferHevc ||
                targetCamId != activeCameraId

        activeWidth = width.coerceAtLeast(640)
        activeHeight = height.coerceAtLeast(360)
        activeFps = fps.coerceIn(15, 60)
        activeBitrateKbps = bitrateKbps.coerceIn(1_500, 35_000)
        preferHevc = useHevc
        activeCameraId = targetCamId
        activeZoomRatio = zoomRatio.coerceIn(0.5f, 10.0f)

        if (!geometryChanged) {
            updateEncoderBitrate(activeBitrateKbps)
            rebuildRepeatingCaptureRequest()
            return
        }

        stop()
        streamingDesired = true
        openRetryCount = 0
        if (orientationListener.canDetectOrientation()) {
            orientationListener.enable()
        }
        ensureThreadsStarted()
        if (!configureHardwareEncoder()) {
            Log.e(TAG, "Hardware MediaCodec initialization failed")
            streamingDesired = false
            return
        }

        openCameraWithRetry()
    }

    @SuppressLint("MissingPermission")
    private fun openCameraWithRetry() {
        if (!streamingDesired) {
            return
        }
        try {
            cameraManager.openCamera(
                activeCameraId,
                object : CameraDevice.StateCallback() {
                    override fun onOpened(camera: CameraDevice) {
                        if (!streamingDesired) {
                            camera.close()
                            return
                        }
                        cameraDevice = camera
                        streaming = true
                        openRetryCount = 0
                        createCameraCaptureSession(camera)
                    }

                    override fun onDisconnected(camera: CameraDevice) {
                        camera.close()
                        cameraDevice = null
                        streaming = false
                    }

                    override fun onError(camera: CameraDevice, error: Int) {
                        Log.e(TAG, "CameraDevice error=$error on id=$activeCameraId")
                        camera.close()
                        cameraDevice = null
                        streaming = false
                        val isTransientInUse =
                            error == CameraDevice.StateCallback.ERROR_CAMERA_IN_USE ||
                                error == CameraDevice.StateCallback.ERROR_MAX_CAMERAS_IN_USE
                        if (isTransientInUse && streamingDesired && openRetryCount < 5) {
                            openRetryCount += 1
                            cameraHandler?.postDelayed({ openCameraWithRetry() }, 350L)
                        }
                    }
                },
                cameraHandler,
            )
        } catch (err: Exception) {
            Log.e(TAG, "Failed to open Camera2 id=$activeCameraId: ${err.message}")
            if (streamingDesired && openRetryCount < 5) {
                openRetryCount += 1
                cameraHandler?.postDelayed({ openCameraWithRetry() }, 350L)
            } else {
                stop()
            }
        }
    }

    fun updateEncoderBitrate(bitrateKbps: Int) {
        activeBitrateKbps = bitrateKbps.coerceIn(1_500, 35_000)
        val codec = mediaCodec ?: return
        try {
            val params = Bundle().apply {
                putInt(MediaCodec.PARAMETER_KEY_VIDEO_BITRATE, activeBitrateKbps * 1000)
            }
            codec.setParameters(params)
        } catch (err: Exception) {
            Log.w(TAG, "Dynamic bitrate adjustment ignored: ${err.message}")
        }
    }

    fun requestInstantSyncKeyframe() {
        val codec = mediaCodec ?: return
        try {
            val params = Bundle().apply {
                putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0)
            }
            codec.setParameters(params)
        } catch (err: Exception) {
            Log.w(TAG, "PLI sync-frame request failed: ${err.message}")
        }
    }

    fun setLensAndZoom(cameraId: String, zoomRatio: Float) {
        val resolved = resolveValidRearCameraId(cameraId)
        activeZoomRatio = zoomRatio.coerceIn(0.5f, 10.0f)
        if (streaming && resolved != activeCameraId) {
            startOrReconfigure(
                width = activeWidth,
                height = activeHeight,
                fps = activeFps,
                bitrateKbps = activeBitrateKbps,
                useHevc = preferHevc,
                cameraId = resolved,
                zoomRatio = activeZoomRatio,
            )
        } else {
            activeCameraId = resolved
            rebuildRepeatingCaptureRequest()
        }
    }

    fun setExposureCompensationEv(evOffset: Float) {
        activeEvOffset = evOffset.coerceIn(-2.0f, 2.0f)
        rebuildRepeatingCaptureRequest()
    }

    fun setTorch(enabled: Boolean) {
        torchEnabled = enabled
        if (streaming) {
            rebuildRepeatingCaptureRequest()
        } else {
            try {
                cameraManager.setTorchMode(resolveValidRearCameraId(activeCameraId), enabled)
            } catch (_: Exception) {
            }
        }
    }

    /**
     * Engages or exits OLED Blackout Mode. When [enabled] is true, the local
     * Flutter preview surface is detached from Camera2's repeating request so
     * 100% of ISP frames go strictly to `MediaCodec`'s hardware input surface.
     */
    fun setOledBlackout(enabled: Boolean) {
        if (oledBlackoutActive == enabled) {
            return
        }
        oledBlackoutActive = enabled
        if (streaming) {
            rebuildRepeatingCaptureRequest()
        }
    }

    fun stop() {
        orientationListener.disable()
        streamingDesired = false
        streaming = false
        openRetryCount = 0
        try {
            captureSession?.stopRepeating()
        } catch (_: Exception) {
        }
        try {
            captureSession?.close()
        } catch (_: Exception) {
        }
        captureSession = null

        try {
            cameraDevice?.close()
        } catch (_: Exception) {
        }
        cameraDevice = null

        try {
            mediaCodec?.stop()
        } catch (_: Exception) {
        }
        try {
            mediaCodec?.release()
        } catch (_: Exception) {
        }
        mediaCodec = null

        try {
            encoderInputSurface?.release()
        } catch (_: Exception) {
        }
        encoderInputSurface = null

        cameraThread?.quitSafely()
        cameraThread = null
        cameraHandler = null

        encoderThread?.quitSafely()
        encoderThread = null
        encoderHandler = null
    }

    private fun ensureThreadsStarted() {
        if (cameraThread == null) {
            cameraThread = HandlerThread("LensBridge-Camera2").also {
                it.start()
                cameraHandler = Handler(it.looper)
            }
        }
        if (encoderThread == null) {
            encoderThread = HandlerThread("LensBridge-MediaCodec").also {
                it.start()
                encoderHandler = Handler(it.looper)
            }
        }
    }

    private fun configureHardwareEncoder(): Boolean {
        val hevcSupported = hasHardwareEncoder(MediaFormat.MIMETYPE_VIDEO_HEVC)
        val mime = if (preferHevc && hevcSupported) {
            usingHevc = true
            MediaFormat.MIMETYPE_VIDEO_HEVC
        } else {
            usingHevc = false
            MediaFormat.MIMETYPE_VIDEO_AVC
        }

        val format = MediaFormat.createVideoFormat(mime, activeWidth, activeHeight).apply {
            setInteger(
                MediaFormat.KEY_COLOR_FORMAT,
                MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface,
            )
            setInteger(MediaFormat.KEY_BIT_RATE, activeBitrateKbps * 1000)
            setInteger(
                MediaFormat.KEY_BITRATE_MODE,
                MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_CBR,
            )
            setInteger(MediaFormat.KEY_FRAME_RATE, activeFps)
            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 2)
            setInteger(MediaFormat.KEY_MAX_B_FRAMES, 0)
            setInteger(MediaFormat.KEY_LATENCY, 1)
            setInteger(MediaFormat.KEY_PRIORITY, 0)
            setInteger(MediaFormat.KEY_OPERATING_RATE, activeFps)
            setInteger(MediaFormat.KEY_COLOR_STANDARD, MediaFormat.COLOR_STANDARD_BT709)
            setInteger(MediaFormat.KEY_COLOR_RANGE, MediaFormat.COLOR_RANGE_LIMITED)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                setInteger(MediaFormat.KEY_PREPEND_HEADER_TO_SYNC_FRAMES, 1)
            }
        }

        return try {
            val codec = MediaCodec.createEncoderByType(mime)
            cacheSensorGeometry(activeCameraId)
            codec.setCallback(
                object : MediaCodec.Callback() {
                    override fun onInputBufferAvailable(mc: MediaCodec, index: Int) {}

                    override fun onOutputBufferAvailable(
                        mc: MediaCodec,
                        index: Int,
                        info: MediaCodec.BufferInfo,
                    ) {
                        try {
                            val isConfig = (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0
                            if (!isConfig && info.presentationTimeUs > 0L) {
                                lastOutputPtsNs = info.presentationTimeUs * 1000L
                            }
                            if (info.size > 0 && NativeMediaBridge.isLoaded) {
                                val outBuf = mc.getOutputBuffer(index)
                                if (outBuf != null && outBuf.isDirect) {
                                    // CRITICAL: Synchronous read at info.offset BEFORE releaseOutputBuffer!
                                    NativeMediaBridge.nativeOnEncodedFrame(
                                        outBuf,
                                        info.offset,
                                        info.size,
                                        info.presentationTimeUs * 1000L,
                                        info.flags,
                                        usingHevc,
                                        currentRotationQuadrant(),
                                        false,
                                    )
                                }
                            }
                        } finally {
                            try {
                                mc.releaseOutputBuffer(index, false)
                            } catch (_: Exception) {
                            }
                        }
                    }

                    override fun onError(mc: MediaCodec, e: MediaCodec.CodecException) {
                        Log.e(TAG, "MediaCodec hardware error: ${e.diagnosticInfo}")
                    }

                    override fun onOutputFormatChanged(mc: MediaCodec, format: MediaFormat) {
                        // Also push csd-0 / csd-1 parameter sets into Rust cache immediately
                        // for OEMs that ignore KEY_PREPEND_HEADER_TO_SYNC_FRAMES.
                        val configPtsNs = EncoderTimestamps.configPtsNs(
                            lastOutputPtsNs,
                            timestampSourceRealtime,
                            SystemClock.elapsedRealtimeNanos(),
                            System.nanoTime(),
                        )
                        for (csdKey in listOf("csd-0", "csd-1", "csd-2")) {
                            val csd = format.getByteBuffer(csdKey) ?: continue
                            if (csd.remaining() > 0 && NativeMediaBridge.isLoaded) {
                                val direct = ByteBuffer.allocateDirect(csd.remaining())
                                direct.put(csd.duplicate())
                                direct.flip()
                                NativeMediaBridge.nativeOnEncodedFrame(
                                    direct,
                                    0,
                                    direct.remaining(),
                                    configPtsNs,
                                    MediaCodec.BUFFER_FLAG_CODEC_CONFIG,
                                    usingHevc,
                                    currentRotationQuadrant(),
                                    false,
                                )
                            }
                        }
                    }
                },
                encoderHandler,
            )
            codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            encoderInputSurface = codec.createInputSurface()
            codec.start()
            mediaCodec = codec
            true
        } catch (err: Exception) {
            Log.e(TAG, "Failed to start $mime encoder: ${err.message}")
            false
        }
    }

    private fun createCameraCaptureSession(camera: CameraDevice) {
        val encSurface = encoderInputSurface ?: return
        val outputs = mutableListOf(OutputConfiguration(encSurface))
        val localPreview = previewSurface
        if (localPreview != null && localPreview.isValid) {
            outputs.add(OutputConfiguration(localPreview))
        }

        val stateCallback = object : CameraCaptureSession.StateCallback() {
            override fun onConfigured(session: CameraCaptureSession) {
                captureSession = session
                rebuildRepeatingCaptureRequest()
            }

            override fun onConfigureFailed(session: CameraCaptureSession) {
                Log.e(TAG, "CameraCaptureSession configure failed")
            }
        }

        try {
            val sessionConfig = SessionConfiguration(
                SessionConfiguration.SESSION_REGULAR,
                outputs,
                Executors.newSingleThreadExecutor(),
                stateCallback,
            )
            camera.createCaptureSession(sessionConfig)
        } catch (err: Exception) {
            Log.e(TAG, "createCaptureSession failed: ${err.message}")
        }
    }

    private fun rebuildRepeatingCaptureRequest() {
        val camera = cameraDevice ?: return
        val session = captureSession ?: return
        val encSurface = encoderInputSurface ?: return

        try {
            val chars = cameraManager.getCameraCharacteristics(activeCameraId)
            val req = camera.createCaptureRequest(CameraDevice.TEMPLATE_RECORD).apply {
                addTarget(encSurface)
                val localPreview = previewSurface
                if (!oledBlackoutActive && localPreview != null && localPreview.isValid) {
                    addTarget(localPreview)
                }

                // Lock constant target FPS range to eliminate variable-FPS motion judder.
                val targetRange = selectLockedFpsRange(chars, activeFps)
                set(CaptureRequest.CONTROL_AE_TARGET_FPS_RANGE, targetRange)
                set(
                    CaptureRequest.CONTROL_AF_MODE,
                    CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_VIDEO,
                )

                // Optical / logical zoom ratio (API 30+) with SCALER_CROP_REGION fallback (API 29).
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    val range = chars.get(CameraCharacteristics.CONTROL_ZOOM_RATIO_RANGE)
                    val clamped = if (range != null) {
                        activeZoomRatio.coerceIn(range.lower, range.upper)
                    } else {
                        activeZoomRatio
                    }
                    set(CaptureRequest.CONTROL_ZOOM_RATIO, clamped)
                } else {
                    applyLegacyCropZoom(this, chars, activeZoomRatio)
                }

                // Exposure compensation EV -> AE compensation steps.
                val aeRange = chars.get(CameraCharacteristics.CONTROL_AE_COMPENSATION_RANGE)
                val aeStep = chars.get(CameraCharacteristics.CONTROL_AE_COMPENSATION_STEP)
                if (aeRange != null && aeStep != null && aeStep.toFloat() > 0f) {
                    val index = (activeEvOffset / aeStep.toFloat())
                        .roundToInt()
                        .coerceIn(aeRange.lower, aeRange.upper)
                    set(CaptureRequest.CONTROL_AE_EXPOSURE_COMPENSATION, index)
                }

                set(
                    CaptureRequest.FLASH_MODE,
                    if (torchEnabled) {
                        CaptureRequest.FLASH_MODE_TORCH
                    } else {
                        CaptureRequest.FLASH_MODE_OFF
                    },
                )
            }
            session.setRepeatingRequest(req.build(), null, cameraHandler)
        } catch (err: Exception) {
            Log.w(TAG, "Failed to update repeating capture request: ${err.message}")
        }
    }

    private fun applyLegacyCropZoom(
        builder: CaptureRequest.Builder,
        chars: CameraCharacteristics,
        zoom: Float,
    ) {
        val sensorRect =
            chars.get(CameraCharacteristics.SENSOR_INFO_ACTIVE_ARRAY_SIZE) ?: return
        val effectiveZoom = zoom.coerceAtLeast(1.0f)
        val cropW = (sensorRect.width() / effectiveZoom).roundToInt()
        val cropH = (sensorRect.height() / effectiveZoom).roundToInt()
        val dx = (sensorRect.width() - cropW) / 2
        val dy = (sensorRect.height() - cropH) / 2
        builder.set(
            CaptureRequest.SCALER_CROP_REGION,
            Rect(dx, dy, dx + cropW, dy + cropH),
        )
    }

    private fun selectLockedFpsRange(
        chars: CameraCharacteristics,
        desiredFps: Int,
    ): Range<Int> {
        val ranges =
            chars.get(CameraCharacteristics.CONTROL_AE_AVAILABLE_TARGET_FPS_RANGES)
                ?: return Range(30, 30)
        ranges.firstOrNull { it.lower == desiredFps && it.upper == desiredFps }
            ?.let { return it }
        ranges.firstOrNull { it.upper == desiredFps }?.let { return it }
        return ranges.maxByOrNull { it.upper } ?: Range(30, 30)
    }

    private fun supports60Fps(cameraId: String): Boolean {
        return try {
            val chars = cameraManager.getCameraCharacteristics(cameraId)
            val ranges =
                chars.get(CameraCharacteristics.CONTROL_AE_AVAILABLE_TARGET_FPS_RANGES)
            ranges?.any { it.upper >= 60 } == true
        } catch (_: Exception) {
            false
        }
    }

    private fun resolveValidRearCameraId(requestedId: String): String {
        val ids = cameraManager.cameraIdList
        if (ids.contains(requestedId)) {
            return requestedId
        }
        for (id in ids) {
            val facing = try {
                cameraManager.getCameraCharacteristics(id)
                    .get(CameraCharacteristics.LENS_FACING)
            } catch (_: Exception) {
                null
            }
            if (facing == CameraCharacteristics.LENS_FACING_BACK) {
                return id
            }
        }
        return ids.firstOrNull() ?: "0"
    }

    private fun cacheSensorGeometry(cameraId: String) {
        try {
            val chars = cameraManager.getCameraCharacteristics(cameraId)
            activeSensorOrientationDeg = chars.get(CameraCharacteristics.SENSOR_ORIENTATION) ?: 90
            activeFrontFacing =
                chars.get(CameraCharacteristics.LENS_FACING) == CameraCharacteristics.LENS_FACING_FRONT
            timestampSourceRealtime =
                chars.get(CameraCharacteristics.SENSOR_INFO_TIMESTAMP_SOURCE) ==
                    CameraCharacteristics.SENSOR_INFO_TIMESTAMP_SOURCE_REALTIME
        } catch (_: Exception) {
            activeSensorOrientationDeg = 90
            activeFrontFacing = false
            timestampSourceRealtime = false
        }
        lastOutputPtsNs = 0L
    }

    /**
     * Pins the stream orientation and adds clockwise quarter turns. Takes effect on the next
     * encoded frame; the Mac rotates every frame by its stamped quadrant.
     */
    fun setCaptureOrientation(lock: CaptureOrientation.Lock, quarterTurns: Int) {
        orientationLock = lock
        extraQuarterTurns = Math.floorMod(quarterTurns, 4)
    }

    /** Clockwise quadrant for the frame being encoded now: sensor mount, pose, user choice. */
    private fun currentRotationQuadrant(): Int =
        CaptureOrientation.streamQuadrant(
            activeSensorOrientationDeg,
            deviceOrientationDeg,
            activeFrontFacing,
            orientationLock,
            extraQuarterTurns,
        )

    private fun compute35mmEquivalentFocalMm(chars: CameraCharacteristics): Double {
        val focal =
            chars.get(CameraCharacteristics.LENS_INFO_AVAILABLE_FOCAL_LENGTHS)
                ?.firstOrNull() ?: return 26.0
        val physical =
            chars.get(CameraCharacteristics.SENSOR_INFO_PHYSICAL_SIZE)
                ?: return 26.0
        val sensorDiag = hypot(physical.width.toDouble(), physical.height.toDouble())
        if (sensorDiag <= 0.1) {
            return 26.0
        }
        // Full-frame 35mm diagonal = 43.27 mm
        return (focal.toDouble() * 43.27) / sensorDiag
    }

    private fun hasHardwareEncoder(mime: String): Boolean {
        val list = MediaCodecList(MediaCodecList.REGULAR_CODECS)
        for (info in list.codecInfos) {
            if (!info.isEncoder) continue
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && !info.isHardwareAccelerated) {
                continue
            }
            if (info.supportedTypes.any { it.equals(mime, ignoreCase = true) }) {
                return true
            }
        }
        return false
    }
}
