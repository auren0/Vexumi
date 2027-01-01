#ifndef VEXUMI_ENGINE_H
#define VEXUMI_ENGINE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#if defined(_WIN32)
  #if defined(VEXUMI_ENGINE_EXPORTS)
    #define VEXUMI_API __declspec(dllexport)
  #else
    #define VEXUMI_API __declspec(dllimport)
  #endif
#else
  #define VEXUMI_API __attribute__((visibility("default")))
#endif

#ifdef __cplusplus
extern "C" {
#endif

typedef struct VexEngine VexEngine;
typedef struct VexExportJob VexExportJob;

typedef enum VexMediaType {
  VEX_MEDIA_UNKNOWN = 0,
  VEX_MEDIA_VIDEO = 1,
  VEX_MEDIA_IMAGE = 2,
  VEX_MEDIA_AUDIO = 3,
} VexMediaType;

typedef struct VexMediaInfo {
  int32_t valid;
  int32_t media_type;
  int64_t duration_us;
  int32_t width;
  int32_t height;
  int32_t fps_num;
  int32_t fps_den;
  int32_t has_video;
  int32_t has_audio;
  int32_t audio_sample_rate;
  int32_t audio_channels;
  int32_t rotation_deg;
  char video_codec[64];
  char audio_codec[64];
  char error_message[256];
} VexMediaInfo;

/* Unknown measurements are zero, or -1 for durations. Rotation follows the
 * FFmpeg display-matrix convention (counterclockwise degrees). */
typedef struct VexPublishMediaV1 {
  int64_t container_duration_us;
  int64_t video_duration_us;
  int64_t audio_duration_us;
  double rotation_deg;
  int32_t has_rotation;
  int32_t has_video;
  int32_t has_audio;
  int32_t width;
  int32_t height;
  int32_t fps_num;
  int32_t fps_den;
  int32_t sar_num;
  int32_t sar_den;
  int32_t audio_sample_rate;
  int32_t audio_channels;
  char container[32];
  char video_codec[32];
  char audio_codec[32];
  char error[160];
} VexPublishMediaV1;


typedef struct VexPlaybackState {
  int64_t position_us;
  int64_t timeline_duration_us;
  int32_t is_playing;
  int32_t is_seeking;
  int32_t preview_width;
  int32_t preview_height;
  int32_t gpu_accelerated;
  int32_t hw_decode_active;
  int64_t last_decode_us;
  int64_t last_composite_us;
  int64_t frames_rendered;
  int64_t dropped_frames;
  double audio_clock_drift_ms;
  // Scrubbing diagnostics
  int64_t seek_requests;
  int64_t seek_completed;
  int64_t stale_frames_dropped;
  int64_t last_seek_latency_us;
  int64_t texture_recreations;
} VexPlaybackState;

typedef struct VexExportStatus {
  int32_t state;  // 0=idle, 1=running, 2=completed, 3=cancelled, 4=failed
  double progress;  // 0.0 .. 1.0
  int64_t current_frame;
  int64_t total_frames;
  int64_t elapsed_ms;
  char selected_encoder[64];
  char error_message[256];
} VexExportStatus;

// Host texture descriptor/callback bridge (platform-agnostic)
typedef struct VexPixelFrame {
  const uint8_t* bgra_data;
  size_t width;
  size_t height;
  void (*release_cb)(void* ctx);
  void* release_ctx;
} VexPixelFrame;

typedef struct VexGpuFrame {
  void* handle;  // DXGI shared HANDLE on Windows
  size_t width;
  size_t height;
  void (*release_cb)(void* ctx);
  void* release_ctx;
} VexGpuFrame;

typedef const VexPixelFrame* (*VexEngineCopyPixelFrameFn)(
    size_t width, size_t height, void* engine_user_data);
typedef const VexGpuFrame* (*VexEngineObtainGpuFrameFn)(
    size_t width, size_t height, void* engine_user_data);

typedef struct VexHostTextureCallbacks {
  void* host_context;
  void* dxgi_adapter;  // IDXGIAdapter* on Windows, optional
  int64_t (*register_gpu_texture)(void* host_context,
                                  VexEngineObtainGpuFrameFn callback,
                                  void* engine_user_data);
  int64_t (*register_pixel_texture)(void* host_context,
                                    VexEngineCopyPixelFrameFn callback,
                                    void* engine_user_data);
  void (*unregister_texture)(void* host_context, int64_t texture_id);
  bool (*mark_frame_available)(void* host_context, int64_t texture_id);
} VexHostTextureCallbacks;

// Host registration (called once by native runner before Dart creates engine)
VEXUMI_API void vex_set_global_texture_host(
    const VexHostTextureCallbacks* callbacks);
VEXUMI_API void vex_clear_global_texture_host(void);

// Engine lifecycle
VEXUMI_API VexEngine* vex_engine_create(int32_t preview_width,
                                        int32_t preview_height,
                                        int32_t cache_budget_mb);
VEXUMI_API void vex_engine_destroy(VexEngine* engine);
VEXUMI_API int64_t vex_engine_get_texture_id(VexEngine* engine);
VEXUMI_API void vex_engine_set_preview_size(VexEngine* engine,
                                            int32_t width,
                                            int32_t height);
VEXUMI_API void vex_engine_release_project_resources(VexEngine* engine);
VEXUMI_API void vex_engine_trim_for_export(VexEngine* engine);

// Timeline sync & playback
VEXUMI_API void vex_engine_set_audio_gain(VexEngine* engine, float gain,
                                          bool monitor);
VEXUMI_API bool vex_engine_sync_timeline_json(VexEngine* engine,
                                              const char* timeline_json);
// Geometry stores four normalized crop margins and destination x/y/width/height.
VEXUMI_API bool vex_engine_preview_clip_geometry(VexEngine* engine,
                                                 const char* clip_id,
                                                 const double geometry[8]);
// Transform stores 6 base values: posX, posY, scaleX, scaleY, rotationDeg, opacity.
VEXUMI_API bool vex_engine_preview_clip_transform(VexEngine* engine,
                                                  const char* clip_id,
                                                  const double transform[6]);
VEXUMI_API void vex_engine_play(VexEngine* engine);
VEXUMI_API void vex_engine_pause(VexEngine* engine);
VEXUMI_API void vex_engine_seek_us(VexEngine* engine, int64_t position_us);
VEXUMI_API void vex_engine_step_frame(VexEngine* engine, int32_t delta_frames);
VEXUMI_API void vex_engine_get_playback_state(VexEngine* engine,
                                              VexPlaybackState* out_state);

// Media inspection, thumbnails & waveforms
VEXUMI_API bool vex_probe_media(const char* file_path, VexMediaInfo* out_info);
VEXUMI_API bool vex_probe_publish_media_v1(const char* file_path, VexPublishMediaV1* out_info);
VEXUMI_API bool vex_extract_thumbnail_png(const char* file_path,
                                          int64_t timestamp_us,
                                          int32_t max_width,
                                          int32_t max_height,
                                          const char* out_png_path);
VEXUMI_API bool vex_extract_waveform_peaks(const char* file_path,
                                           int32_t bucket_count,
                                           float* out_peaks);
VEXUMI_API bool vex_generate_proxy_mp4(const char* src_path,
                                        const char* out_proxy_path,
                                        int32_t max_height);

// Real frame-based scene change analysis. Samples [sample_count] positions
// evenly across the source and writes normalized 0..1 visual-change scores.
// Returns the number of scores written, or -1 on failure.
VEXUMI_API int32_t vex_analyze_scene_changes(const char* file_path,
                                             int32_t sample_count,
                                             float* out_scores,
                                             int32_t max_samples);

// Export
VEXUMI_API VexExportJob* vex_export_start(VexEngine* engine,
                                          const char* export_spec_json);
VEXUMI_API void vex_export_poll(VexExportJob* job, VexExportStatus* out_status);
VEXUMI_API void vex_export_cancel(VexExportJob* job);
VEXUMI_API void vex_export_destroy(VexExportJob* job);

// Utilities & diagnostics
VEXUMI_API const char* vex_get_last_error(VexEngine* engine);
VEXUMI_API int32_t vex_get_available_h264_encoders(char* out_buf,
                                                   int32_t buf_size);

// Headless frame render helper (used by C++ tests and thumbnail snapshots)
VEXUMI_API bool vex_engine_render_frame_bgra(VexEngine* engine,
                                             int64_t timestamp_us,
                                             int32_t width,
                                             int32_t height,
                                             uint8_t* out_bgra);

#ifdef __cplusplus
}
#endif

#endif  // VEXUMI_ENGINE_H
