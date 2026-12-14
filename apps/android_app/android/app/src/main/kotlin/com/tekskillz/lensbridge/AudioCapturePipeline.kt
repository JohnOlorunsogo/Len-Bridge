package com.tekskillz.lensbridge

import android.annotation.SuppressLint
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import android.os.Build
import android.os.Process
import android.os.SystemClock
import android.util.Log
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Low-latency 48 kHz mono 16-bit PCM microphone pipeline (`CAMCORDER` preset +
 * `PERFORMANCE_MODE_LOW_LATENCY`) feeding 20 ms (`960` samples) frames directly
 * into Rust Opus (`NativeMediaBridge.nativeOnAudioPcm16`).
 */
class AudioCapturePipeline {
    companion object {
        private const val TAG = "LensBridgeAudio"
        private const val SAMPLE_RATE_HZ = 48_000
        private const val FRAME_SAMPLES_20MS = 960
        private const val FRAME_BYTES_20MS = FRAME_SAMPLES_20MS * 2
    }

    private val running = AtomicBoolean(false)
    private var captureThread: Thread? = null
    private var audioRecord: AudioRecord? = null

    @SuppressLint("MissingPermission")
    fun start(): Boolean {
        if (running.getAndSet(true)) {
            return true
        }
        val minBuf = AudioRecord.getMinBufferSize(
            SAMPLE_RATE_HZ,
            AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT,
        )
        if (minBuf <= 0) {
            running.set(false)
            return false
        }
        val bufferBytes = maxOf(minBuf, FRAME_BYTES_20MS * 2)

        val format = AudioFormat.Builder()
            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
            .setSampleRate(SAMPLE_RATE_HZ)
            .setChannelMask(AudioFormat.CHANNEL_IN_MONO)
            .build()

        // Using native 48 kHz + minimal 2x20ms buffer triggers Android AudioFlinger fast-capture track.
        val builder = AudioRecord.Builder()
            .setAudioSource(MediaRecorder.AudioSource.CAMCORDER)
            .setAudioFormat(format)
            .setBufferSizeInBytes(bufferBytes)

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            builder.setPrivacySensitive(false)
        }

        val recorder = try {
            builder.build()
        } catch (err: Exception) {
            Log.e(TAG, "Failed to initialize low-latency AudioRecord: ${err.message}")
            running.set(false)
            return false
        }

        if (recorder.state != AudioRecord.STATE_INITIALIZED) {
            recorder.release()
            running.set(false)
            return false
        }

        audioRecord = recorder
        recorder.startRecording()

        captureThread = Thread({
            Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO)
            val directBuf = ByteBuffer.allocateDirect(FRAME_BYTES_20MS)
                .order(ByteOrder.nativeOrder())

            while (running.get()) {
                directBuf.clear()
                val readBytes = recorder.read(
                    directBuf,
                    FRAME_BYTES_20MS,
                    AudioRecord.READ_BLOCKING,
                )
                if (readBytes >= 2 && NativeMediaBridge.isLoaded) {
                    val sampleCount = readBytes / 2
                    val ptsNs = SystemClock.elapsedRealtimeNanos()
                    NativeMediaBridge.nativeOnAudioPcm16(
                        directBuf,
                        0,
                        sampleCount,
                        ptsNs,
                    )
                }
            }
        }, "LensBridge-Audio48k").also { it.start() }

        return true
    }

    fun stop() {
        if (!running.getAndSet(false)) {
            return
        }
        try {
            audioRecord?.stop()
        } catch (_: Exception) {
        }
        try {
            captureThread?.join(300)
        } catch (_: InterruptedException) {
        }
        captureThread = null
        audioRecord?.release()
        audioRecord = null
    }
}
