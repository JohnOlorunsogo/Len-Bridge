#ifndef LENSBRIDGE_MEDIA_FFI_H
#define LENSBRIDGE_MEDIA_FFI_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Codec identifiers passed to LensBridgeVideoFrameCallback:
// 0 = HEVC (H.265 HVCC 4-byte big-endian length-prefixed slices)
// 1 = AVC  (H.264 AVCC 4-byte big-endian length-prefixed slices)
typedef struct LensBridgeVideoFrameView {
  uint32_t codec_id;
  uint32_t frame_id;
  uint64_t mac_host_pts_ns;
  uint8_t rotation_quadrant;
  bool is_idr;
  bool mirror_horizontal;
  const uint8_t* vps_ptr;
  size_t vps_len;
  const uint8_t* sps_ptr;
  size_t sps_len;
  const uint8_t* pps_ptr;
  size_t pps_len;
  const uint8_t* hvcc_nals_ptr;
  size_t hvcc_nals_len;
} LensBridgeVideoFrameView;

typedef void (*LensBridgeVideoFrameCallback)(
    void* user_context,
    const LensBridgeVideoFrameView* frame);

void lensbridge_register_video_sink(
    void* user_context,
    LensBridgeVideoFrameCallback callback);

void lensbridge_unregister_video_sink(void);

void lensbridge_notify_dal_demand(
    uint32_t active_client_count,
    uint32_t requested_width,
    uint32_t requested_height,
    uint32_t requested_fps);

int32_t lensbridge_init_audio_shm(uint32_t channels);

int32_t lensbridge_write_audio_shm(
    const float* interleaved_pcm,
    size_t sample_count,
    uint64_t host_time_ns);

#ifdef __cplusplus
}
#endif

#endif  // LENSBRIDGE_MEDIA_FFI_H
