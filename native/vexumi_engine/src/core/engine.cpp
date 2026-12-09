#include "vexumi_engine.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdio>
#include <cstring>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "audio_mixer.hpp"
#include "compositor.hpp"
#include "frame_cache.hpp"
#include "media_decoder.hpp"
#include "rational_time.hpp"
#include "text_renderer.hpp"
#include "timeline_model.hpp"

#if defined(_WIN32)
#include "platform/windows/audio_sink_wasapi.hpp"
#include "platform/windows/gpu_compositor_d3d11.hpp"
#endif

namespace {

std::mutex g_host_mu;
VexHostTextureCallbacks g_host_callbacks{};
bool g_has_host = false;

}  // namespace

struct VexEngine {
  int32_t preview_width = 1280;
  int32_t preview_height = 720;

  vexumi::FrameCache frame_cache;
  vexumi::MediaDecoderPool decoder_pool;
  vexumi::TextRenderer text_renderer;
  vexumi::CompositorCpu cpu_compositor;
  vexumi::AudioMixer audio_mixer;
  static_assert(std::atomic<float>::is_always_lock_free);
  std::atomic<float> playback_master_gain{1.0f};
  std::atomic<float> monitor_gain{1.0f};

#if defined(_WIN32)
  vexumi::GpuCompositorD3D11 gpu_compositor;
  vexumi::AudioSinkWasapi audio_sink;
#endif

  std::mutex timeline_mu;
  vexumi::TimelineSnapshot snapshot;
  std::string last_timeline_json;
  std::atomic<uint64_t> timeline_version{0};
  std::atomic<uint64_t> rendered_timeline_version{0};

  std::atomic<bool> is_playing{false};
  std::atomic<bool> stop_requested{false};
  std::atomic<bool> dirty_frame{true};
  std::atomic<int64_t> position_us{0};
  std::atomic<int64_t> timeline_duration_us{0};
  std::atomic<int32_t> fps_num{30};
  std::atomic<int32_t> fps_den{1};
  std::atomic<int32_t> req_preview_w{1280};
  std::atomic<int32_t> req_preview_h{720};
  std::atomic<int64_t> size_generation{0};

  // Profiling metrics
  std::atomic<int64_t> last_composite_us{0};
  std::atomic<int64_t> frames_rendered{0};
  std::atomic<int64_t> dropped_frames{0};
  std::atomic<bool> gpu_active{false};
  std::atomic<bool> hw_decode_active{false};

  // Scrubbing diagnostics / coalescing
  std::atomic<int64_t> seek_generation{0};
  std::atomic<int64_t> seek_requests{0};
  std::atomic<int64_t> seek_completed{0};
  std::atomic<int64_t> stale_frames_dropped{0};
  std::atomic<int64_t> last_seek_latency_us{0};
  std::atomic<int64_t> texture_recreations{0};
  std::atomic<int64_t> last_decode_us{0};
  std::atomic<bool> is_seeking{false};

  // Playback timing (all protected by clock_mu for monotonic handoff)
  std::mutex clock_mu;
  int64_t play_anchor_us = 0;
  int64_t last_play_target_us = 0;
  std::chrono::steady_clock::time_point wall_anchor;
  int64_t audio_base_samples = 0;
  int32_t audio_last_chunk_frames = 0;
  std::chrono::steady_clock::time_point audio_last_pull_time;
  bool audio_clock_engaged = false;

  // CPU pixel buffer double-buffer for PixelBufferTexture fallback
  std::mutex pixel_mu;
  std::vector<uint8_t> pixel_front;
  std::vector<uint8_t> pixel_back;
  int32_t pixel_w = 0;
  int32_t pixel_h = 0;
  VexPixelFrame pixel_desc{};
  VexGpuFrame gpu_desc{};

  int64_t texture_id = -1;
  VexHostTextureCallbacks host{};
  bool has_host = false;

  std::mutex cv_mu;
  std::condition_variable cv;
  std::thread render_thread;

  std::mutex err_mu;
  std::string last_error;

  VexEngine(int32_t w, int32_t h, int32_t cache_mb)
      : preview_width(std::max(64, w)),
        preview_height(std::max(64, h)),
        frame_cache(static_cast<size_t>(std::max(32, cache_mb)) * 1024ULL * 1024ULL),
        decoder_pool(true) {
    req_preview_w.store(preview_width);
    req_preview_h.store(preview_height);
  }

  ~VexEngine() {
    stop_requested.store(true);
    is_playing.store(false);
#if defined(_WIN32)
    audio_sink.stop();
#endif
    cv.notify_all();
    if (render_thread.joinable()) {
      render_thread.join();
    }
    if (has_host && texture_id >= 0 && host.unregister_texture) {
      host.unregister_texture(host.host_context, texture_id);
      texture_id = -1;
    }
#if defined(_WIN32)
    gpu_compositor.shutdown();
#endif
  }

  void set_error(const std::string& msg) {
    std::lock_guard<std::mutex> lock(err_mu);
    last_error = msg;
  }

  static const VexGpuFrame* on_obtain_gpu_frame(size_t /*w*/,
                                                size_t /*h*/,
                                                void* user_data) {
    auto* self = static_cast<VexEngine*>(user_data);
    if (!self) return nullptr;
#if defined(_WIN32)
    HANDLE handle = nullptr;
    void (*rel_cb)(void*) = nullptr;
    void* rel_ctx = nullptr;
    int32_t fw = 0, fh = 0;
    if (!self->gpu_compositor.acquire_front_surface(&handle, &rel_cb, &rel_ctx,
                                                    &fw, &fh)) {
      return nullptr;
    }
    std::lock_guard<std::mutex> lock(self->pixel_mu);
    self->gpu_desc.handle = handle;
    self->gpu_desc.width = static_cast<size_t>(fw);
    self->gpu_desc.height = static_cast<size_t>(fh);
    self->gpu_desc.release_cb = rel_cb;
    self->gpu_desc.release_ctx = rel_ctx;
    return &self->gpu_desc;
#else
    return nullptr;
#endif
  }

  static const VexPixelFrame* on_copy_pixel_frame(size_t /*w*/,
                                                  size_t /*h*/,
                                                  void* user_data) {
    auto* self = static_cast<VexEngine*>(user_data);
    if (!self) return nullptr;
    std::lock_guard<std::mutex> lock(self->pixel_mu);
    if (self->pixel_front.empty() || self->pixel_w <= 0 || self->pixel_h <= 0) {
      return nullptr;
    }
    self->pixel_desc.bgra_data = self->pixel_front.data();
    self->pixel_desc.width = static_cast<size_t>(self->pixel_w);
    self->pixel_desc.height = static_cast<size_t>(self->pixel_h);
    self->pixel_desc.release_cb = nullptr;
    self->pixel_desc.release_ctx = nullptr;
    return &self->pixel_desc;
  }

  void render_loop() {
    while (!stop_requested.load()) {
      int64_t target_us = 0;
      bool playing = is_playing.load();
      const bool was_dirty = dirty_frame.exchange(false);
      bool need_render = false;
      int64_t render_elapsed_us = 0;

      if (playing) {
        const int64_t dur = timeline_duration_us.load();
        {
          std::lock_guard<std::mutex> lock(clock_mu);
          const auto now = std::chrono::steady_clock::now();
          int64_t raw_target_us = 0;
          if (audio_clock_engaged) {
            const int64_t base_us =
                play_anchor_us +
                (audio_base_samples * 1000000LL) /
                    vexumi::AudioMixer::kSampleRate;
            const int64_t chunk_dur_us =
                (static_cast<int64_t>(audio_last_chunk_frames) * 1000000LL) /
                vexumi::AudioMixer::kSampleRate;
            const int64_t since_pull_us = std::max<int64_t>(
                0, std::chrono::duration_cast<std::chrono::microseconds>(
                       now - audio_last_pull_time)
                       .count());
            raw_target_us = base_us + std::min(chunk_dur_us, since_pull_us);
          } else {
            const int64_t elapsed_us = std::max<int64_t>(
                0, std::chrono::duration_cast<std::chrono::microseconds>(
                       now - wall_anchor)
                       .count());
            raw_target_us = play_anchor_us + elapsed_us;
          }
          target_us = std::max<int64_t>(
              0, std::max(last_play_target_us, raw_target_us));
          last_play_target_us = target_us;
        }
        if (dur > 0 && target_us >= dur) {
          target_us = dur;
          {
            std::lock_guard<std::mutex> lock(clock_mu);
            last_play_target_us = dur;
          }
          is_playing.store(false);
          playing = false;
#if defined(_WIN32)
          audio_sink.stop();
#endif
        }
        position_us.store(target_us);
        need_render = true;
      } else if (was_dirty) {
        target_us = position_us.load();
        need_render = true;
      }

      if (need_render) {
        const int32_t pw = std::max(64, req_preview_w.load());
        const int32_t ph = std::max(64, req_preview_h.load());
        const int64_t render_size_gen = size_generation.load();
        const int64_t render_seek_gen = seek_generation.load();
        vexumi::TimelineSnapshot snap;
        {
          std::lock_guard<std::mutex> lock(timeline_mu);
          snap = snapshot;
        }
        const uint64_t render_tl_ver = snap.version;

        auto is_stale = [&]() -> bool {
          return stop_requested.load() ||
                 seek_generation.load() != render_seek_gen ||
                 timeline_version.load() != render_tl_ver ||
                 size_generation.load() != render_size_gen;
        };

        const auto t0 = std::chrono::steady_clock::now();
        bool rendered = false;

        auto layers = vexumi::gather_layers_at(
            snap, target_us, pw, ph, decoder_pool, &frame_cache, text_renderer,
            is_stale);

        if (!is_stale()) {
#if defined(_WIN32)
          if (gpu_active.load()) {
            bool resized = false;
            rendered = gpu_compositor.composite_layers(
                layers, pw, ph, is_stale, &resized, snap.background_argb);
            if (resized) {
              texture_recreations.fetch_add(1);
            }
          }
#endif
          if (!rendered && !gpu_active.load()) {
            if (cpu_compositor.composite_layers(layers, pw, ph, pixel_back,
                                                 snap.background_argb) &&
                !is_stale()) {
              std::lock_guard<std::mutex> lock(pixel_mu);
              if (!is_stale()) {
                pixel_front.swap(pixel_back);
                pixel_w = pw;
                pixel_h = ph;
                rendered = true;
              }
            }
          }
        }

        const auto t1 = std::chrono::steady_clock::now();
        render_elapsed_us =
            std::chrono::duration_cast<std::chrono::microseconds>(t1 - t0)
                .count();
        last_composite_us.store(render_elapsed_us);

        if (is_stale()) {
          stale_frames_dropped.fetch_add(1);
          dropped_frames.fetch_add(1);
          // Keep the previous valid surface on screen and immediately render
          // the newest timeline version / seek position on the next iteration.
          dirty_frame.store(true);
        } else if (rendered) {
          rendered_timeline_version.store(render_tl_ver);
          hw_decode_active.store(decoder_pool.any_hw_active());
          frames_rendered.fetch_add(1);
          last_decode_us.store(render_elapsed_us);
          if (is_seeking.load()) {
            last_seek_latency_us.store(render_elapsed_us);
            seek_completed.fetch_add(1);
            is_seeking.store(false);
          }
          if (has_host && texture_id >= 0 && host.mark_frame_available) {
            host.mark_frame_available(host.host_context, texture_id);
          }
        }
      }

      if (is_playing.load()) {
        int32_t fn = std::max(1, fps_num.load());
        int32_t fd = std::max(1, fps_den.load());
        int64_t frame_period_us =
            std::clamp((1000000LL * fd) / fn, int64_t{8000}, int64_t{100000});
        int64_t wait_us =
            std::max<int64_t>(1000, frame_period_us - render_elapsed_us);
        std::unique_lock<std::mutex> lock(cv_mu);
        cv.wait_for(lock, std::chrono::microseconds(wait_us), [this]() {
          return stop_requested.load() || !is_playing.load() || dirty_frame.load();
        });
      } else {
        std::unique_lock<std::mutex> lock(cv_mu);
        cv.wait_for(lock, std::chrono::milliseconds(100), [this]() {
          return stop_requested.load() || is_playing.load() || dirty_frame.load();
        });
      }
    }
  }
};

extern "C" VEXUMI_API void vex_set_global_texture_host(
    const VexHostTextureCallbacks* callbacks) {
  std::lock_guard<std::mutex> lock(g_host_mu);
  if (callbacks) {
    g_host_callbacks = *callbacks;
    g_has_host = true;
  } else {
    std::memset(&g_host_callbacks, 0, sizeof(g_host_callbacks));
    g_has_host = false;
  }
}

extern "C" VEXUMI_API void vex_clear_global_texture_host(void) {
  std::lock_guard<std::mutex> lock(g_host_mu);
  std::memset(&g_host_callbacks, 0, sizeof(g_host_callbacks));
  g_has_host = false;
}

extern "C" VEXUMI_API VexEngine* vex_engine_create(int32_t preview_width,
                                                   int32_t preview_height,
                                                   int32_t cache_budget_mb) {
  auto* eng = new VexEngine(preview_width, preview_height, cache_budget_mb);
  {
    std::lock_guard<std::mutex> lock(g_host_mu);
    if (g_has_host) {
      eng->host = g_host_callbacks;
      eng->has_host = true;
    }
  }

  if (eng->has_host) {
#if defined(_WIN32)
    if (eng->host.register_gpu_texture &&
        eng->gpu_compositor.init(
            static_cast<IDXGIAdapter*>(eng->host.dxgi_adapter),
            eng->preview_width, eng->preview_height)) {
      eng->texture_id = eng->host.register_gpu_texture(
          eng->host.host_context, &VexEngine::on_obtain_gpu_frame, eng);
      if (eng->texture_id >= 0) {
        eng->gpu_active.store(true);
      } else {
        eng->gpu_compositor.shutdown();
      }
    }
#endif
    if (eng->texture_id < 0 && eng->host.register_pixel_texture) {
      eng->texture_id = eng->host.register_pixel_texture(
          eng->host.host_context, &VexEngine::on_copy_pixel_frame, eng);
    }
  }

  eng->render_thread = std::thread(&VexEngine::render_loop, eng);
  return eng;
}

extern "C" VEXUMI_API void vex_engine_destroy(VexEngine* engine) {
  delete engine;
}

extern "C" VEXUMI_API int64_t vex_engine_get_texture_id(VexEngine* engine) {
  return engine ? engine->texture_id : -1;
}

extern "C" VEXUMI_API void vex_engine_set_preview_size(VexEngine* engine,
                                                       int32_t width,
                                                       int32_t height) {
  if (!engine) return;
  const int32_t clamped_w = std::clamp(width, 64, 3840);
  const int32_t clamped_h = std::clamp(height, 64, 2160);
  if (engine->req_preview_w.load() == clamped_w &&
      engine->req_preview_h.load() == clamped_h) {
    return;
  }
  engine->req_preview_w.store(clamped_w);
  engine->req_preview_h.store(clamped_h);
  engine->size_generation.fetch_add(1);
  engine->dirty_frame.store(true);
  engine->cv.notify_all();
}

extern "C" VEXUMI_API bool vex_engine_sync_timeline_json(
    VexEngine* engine,
    const char* timeline_json) {
  if (!engine || !timeline_json) return false;
  {
    std::lock_guard<std::mutex> lock(engine->timeline_mu);
    if (engine->timeline_version.load() > 0 &&
        engine->last_timeline_json == timeline_json) {
      return true;
    }
  }
  vexumi::TimelineSnapshot parsed;
  std::string err;
  if (!vexumi::TimelineSnapshot::parse_from_json(timeline_json, parsed, err)) {
    engine->set_error(err);
    return false;
  }
  std::vector<std::string> active_clip_ids;
  active_clip_ids.reserve(parsed.clips.size());
  for (const auto& c : parsed.clips) {
    if (!c.id.empty()) {
      active_clip_ids.push_back(c.id);
    }
  }
  engine->decoder_pool.sync_active_clips(active_clip_ids);

  {
    std::lock_guard<std::mutex> lock(engine->timeline_mu);
    const uint64_t next_ver = engine->timeline_version.fetch_add(1) + 1;
    parsed.version = next_ver;
    engine->last_timeline_json = timeline_json;
    engine->timeline_duration_us.store(parsed.total_duration_us);
    engine->fps_num.store(parsed.fps_num);
    engine->fps_den.store(parsed.fps_den);
    engine->playback_master_gain.store(parsed.master_gain, std::memory_order_relaxed);
    engine->snapshot = std::move(parsed);
  }
  engine->dirty_frame.store(true);
  engine->cv.notify_all();
  return true;
}

extern "C" VEXUMI_API bool vex_engine_preview_clip_geometry(
    VexEngine* engine, const char* clip_id, const double geometry[8]) {
  if (!engine || !clip_id || !geometry) return false;
  for (size_t i = 0; i < 8; ++i) {
    if (!std::isfinite(geometry[i]) || geometry[i] < 0.0 || geometry[i] > 1.0) {
      return false;
    }
  }
  constexpr double tolerance = 1e-9;
  if (geometry[0] + geometry[2] > 0.98 + tolerance ||
      geometry[1] + geometry[3] > 0.98 + tolerance ||
      geometry[4] + geometry[6] > 1.0 + tolerance ||
      geometry[5] + geometry[7] > 1.0 + tolerance ||
      geometry[6] < 0.02 - tolerance || geometry[7] < 0.02 - tolerance) {
    return false;
  }
  {
    std::lock_guard<std::mutex> lock(engine->timeline_mu);
    auto& snap = engine->snapshot;
    auto clip = std::find_if(snap.clips.begin(), snap.clips.end(),
        [clip_id](const vexumi::TimelineClip& c) { return c.id == clip_id; });
    if (clip == snap.clips.end() || !clip->placement.enabled) return false;
    clip->crop = {geometry[0], geometry[1], geometry[2], geometry[3]};
    clip->placement.x = geometry[4];
    clip->placement.y = geometry[5];
    clip->placement.width = geometry[6];
    clip->placement.height = geometry[7];
    // Let the current frame finish while dragging. The dirty flag schedules
    // the newest geometry without starving preview during rapid edits.
    engine->last_timeline_json.clear();
  }
  engine->dirty_frame.store(true);
  engine->cv.notify_all();
  return true;
}

extern "C" VEXUMI_API void vex_engine_set_audio_gain(VexEngine* engine,
                                                      float gain,
                                                      bool monitor) {
  if (!engine || !std::isfinite(gain)) return;
  auto& target = monitor ? engine->monitor_gain : engine->playback_master_gain;
  target.store(std::clamp(gain, 0.0f, 1.0f), std::memory_order_relaxed);
}

extern "C" VEXUMI_API void vex_engine_play(VexEngine* engine) {
  if (!engine) return;
  if (engine->is_playing.load()) return;

  int64_t cur = engine->position_us.load();
  const int64_t dur = engine->timeline_duration_us.load();
  if (dur > 0 && cur >= dur) {
    cur = 0;
    engine->position_us.store(0);
  }

  {
    std::lock_guard<std::mutex> lock(engine->clock_mu);
    engine->play_anchor_us = cur;
    engine->last_play_target_us = cur;
    engine->wall_anchor = std::chrono::steady_clock::now();
    engine->audio_base_samples = 0;
    engine->audio_last_chunk_frames = 0;
    engine->audio_clock_engaged = false;
  }
  engine->is_playing.store(true);

#if defined(_WIN32)
  engine->audio_mixer.reset_gain();
  engine->audio_sink.start([engine](float* out, int32_t frame_count) {
    if (!engine->is_playing.load()) {
      std::memset(out, 0, static_cast<size_t>(frame_count) * 8);
      return;
    }
    int64_t block_us = 0;
    {
      std::lock_guard<std::mutex> lock(engine->clock_mu);
      const auto now = std::chrono::steady_clock::now();
      if (!engine->audio_clock_engaged) {
        const int64_t elapsed_us = std::max<int64_t>(
            0, std::chrono::duration_cast<std::chrono::microseconds>(
                   now - engine->wall_anchor)
                   .count());
        const int64_t handoff_us =
            std::max(engine->last_play_target_us,
                     engine->play_anchor_us + elapsed_us);
        engine->play_anchor_us = handoff_us;
        engine->last_play_target_us = handoff_us;
        engine->audio_base_samples = 0;
        engine->audio_last_chunk_frames = frame_count;
        engine->audio_last_pull_time = now;
        engine->audio_clock_engaged = true;
        block_us = handoff_us;
      } else {
        engine->audio_base_samples += engine->audio_last_chunk_frames;
        engine->audio_last_chunk_frames = frame_count;
        engine->audio_last_pull_time = now;
        block_us = engine->play_anchor_us +
                   (engine->audio_base_samples * 1000000LL) /
                       vexumi::AudioMixer::kSampleRate;
      }
    }

    vexumi::TimelineSnapshot snap;
    {
      std::lock_guard<std::mutex> lock(engine->timeline_mu);
      snap = engine->snapshot;
    }
    snap.master_gain = engine->playback_master_gain.load(std::memory_order_relaxed);
    engine->audio_mixer.mix_block(
        snap, block_us, frame_count, engine->decoder_pool, out,
        engine->monitor_gain.load(std::memory_order_relaxed), true);
  });
#endif

  engine->cv.notify_all();
}

extern "C" VEXUMI_API void vex_engine_pause(VexEngine* engine) {
  if (!engine) return;
  engine->is_playing.store(false);
#if defined(_WIN32)
  engine->audio_sink.stop();
#endif
  engine->dirty_frame.store(true);
  engine->cv.notify_all();
}

extern "C" VEXUMI_API void vex_engine_seek_us(VexEngine* engine,
                                              int64_t position_us) {
  if (!engine) return;
  const int64_t dur = engine->timeline_duration_us.load();
  int64_t clamped = std::max<int64_t>(0, position_us);
  if (dur > 0) clamped = std::min(clamped, dur);

  engine->position_us.store(clamped);
  engine->seek_requests.fetch_add(1);
  engine->seek_generation.fetch_add(1);
  engine->is_seeking.store(true);
  {
    std::lock_guard<std::mutex> lock(engine->clock_mu);
    engine->play_anchor_us = clamped;
    engine->last_play_target_us = clamped;
    engine->wall_anchor = std::chrono::steady_clock::now();
    engine->audio_base_samples = 0;
    engine->audio_last_chunk_frames = 0;
    engine->audio_clock_engaged = false;
  }
  engine->dirty_frame.store(true);
  engine->cv.notify_all();
}

extern "C" VEXUMI_API void vex_engine_step_frame(VexEngine* engine,
                                                 int32_t delta_frames) {
  if (!engine) return;
  if (engine->is_playing.load()) {
    vex_engine_pause(engine);
  }
  const int32_t fn = std::max(1, engine->fps_num.load());
  const int32_t fd = std::max(1, engine->fps_den.load());
  const int64_t cur_frame =
      vexumi::us_to_frame_index(engine->position_us.load(), fn, fd);
  const int64_t next_frame = std::max<int64_t>(0, cur_frame + delta_frames);
  vex_engine_seek_us(engine, vexumi::frame_index_to_us(next_frame, fn, fd));
}

extern "C" VEXUMI_API void vex_engine_get_playback_state(
    VexEngine* engine,
    VexPlaybackState* out_state) {
  if (!out_state) return;
  std::memset(out_state, 0, sizeof(*out_state));
  if (!engine) return;
  out_state->position_us = engine->position_us.load();
  out_state->timeline_duration_us = engine->timeline_duration_us.load();
  out_state->is_playing = engine->is_playing.load() ? 1 : 0;
  out_state->preview_width = engine->req_preview_w.load();
  out_state->preview_height = engine->req_preview_h.load();
  out_state->gpu_accelerated = engine->gpu_active.load() ? 1 : 0;
  out_state->hw_decode_active = engine->hw_decode_active.load() ? 1 : 0;
  out_state->last_composite_us = engine->last_composite_us.load();
  out_state->frames_rendered = engine->frames_rendered.load();
  out_state->dropped_frames = engine->dropped_frames.load();
  out_state->is_seeking = engine->is_seeking.load() ? 1 : 0;
  out_state->last_decode_us = engine->last_decode_us.load();
  out_state->seek_requests = engine->seek_requests.load();
  out_state->seek_completed = engine->seek_completed.load();
  out_state->stale_frames_dropped = engine->stale_frames_dropped.load();
  out_state->last_seek_latency_us = engine->last_seek_latency_us.load();
  out_state->texture_recreations = engine->texture_recreations.load();
}

extern "C" VEXUMI_API const char* vex_get_last_error(VexEngine* engine) {
  if (!engine) return "";
  std::lock_guard<std::mutex> lock(engine->err_mu);
  return engine->last_error.c_str();
}

extern "C" VEXUMI_API bool vex_engine_render_frame_bgra(VexEngine* engine,
                                                        int64_t timestamp_us,
                                                        int32_t width,
                                                        int32_t height,
                                                        uint8_t* out_bgra) {
  if (!engine || !out_bgra || width <= 0 || height <= 0) return false;
  vexumi::TimelineSnapshot snap;
  {
    std::lock_guard<std::mutex> lock(engine->timeline_mu);
    snap = engine->snapshot;
  }
  std::vector<uint8_t> buf;
  if (!engine->cpu_compositor.render_frame(snap, timestamp_us, width, height,
                                           engine->decoder_pool,
                                           &engine->frame_cache,
                                           engine->text_renderer, buf)) {
    return false;
  }
  std::memcpy(out_bgra, buf.data(), buf.size());
  return true;
}
