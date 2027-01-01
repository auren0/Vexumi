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
#include "playback_grid.hpp"
#include "prefetch_queue.hpp"
#include "rational_time.hpp"
#include "seek_coalescer.hpp"
#include "text_renderer.hpp"
#include "timeline_model.hpp"

#if defined(_WIN32)
#include <malloc.h>
#include <windows.h>

#include "platform/windows/audio_sink_wasapi.hpp"
#include "platform/windows/gpu_compositor_d3d11.hpp"
#endif

namespace {

std::mutex g_host_mu;
VexHostTextureCallbacks g_host_callbacks{};
bool g_has_host = false;

constexpr size_t kPrefetchQueueCapacity = 4;

inline int64_t steady_now_us() {
  return std::chrono::duration_cast<std::chrono::microseconds>(
             std::chrono::steady_clock::now().time_since_epoch())
      .count();
}

}  // namespace

struct VexEngine {
  struct PrefetchedFrame {
    std::shared_ptr<const vexumi::TimelineSnapshot> snapshot;
    std::vector<vexumi::ResolvedLayer> layers;
    uint64_t timeline_version = 0;
    int64_t size_generation = 0;
    int64_t seek_generation = 0;
    int32_t preview_w = 0;
    int32_t preview_h = 0;
    int64_t decode_elapsed_us = 0;
  };

  struct PrefetchConfig {
    uint64_t epoch = 0;
    std::shared_ptr<const vexumi::TimelineSnapshot> snapshot;
    uint64_t timeline_version = 0;
    int64_t size_generation = 0;
    int64_t seek_generation = 0;
    int32_t preview_w = 1280;
    int32_t preview_h = 720;
    int32_t fps_num = 30;
    int32_t fps_den = 1;
    int64_t duration_us = 0;
  };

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
  HANDLE render_wakeup_event = nullptr;
#endif

  std::mutex timeline_mu;
  std::shared_ptr<const vexumi::TimelineSnapshot> snapshot_ptr =
      std::make_shared<vexumi::TimelineSnapshot>();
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
  std::atomic<double> audio_clock_drift_ms{0.0};

  // Scrubbing diagnostics / coalescing
  std::mutex seek_mu;
  vexumi::SeekCoalescer seek_coalescer;
  std::atomic<int64_t> seek_generation{0};
  std::atomic<int64_t> seek_requests{0};
  std::atomic<int64_t> seek_completed{0};
  std::atomic<int64_t> stale_frames_dropped{0};
  std::atomic<int64_t> last_seek_latency_us{0};
  std::atomic<int64_t> texture_recreations{0};
  std::atomic<int64_t> last_decode_us{0};
  std::atomic<bool> is_seeking{false};

  // Playback timing (all protected by clock_mu)
  std::mutex clock_mu;
  vexumi::PlaybackFrameGrid playback_grid;
  int64_t play_anchor_us = 0;
  int64_t last_play_target_us = 0;
  int64_t audio_base_samples = 0;
  int32_t audio_last_chunk_frames = 0;
  bool audio_clock_engaged = false;

  // Bounded look-ahead prefetch pipeline
  std::mutex prefetch_cfg_mu;
  PrefetchConfig prefetch_cfg;
  vexumi::BoundedPrefetchQueue<PrefetchedFrame> prefetch_queue{
      kPrefetchQueueCapacity};
  std::thread prefetch_thread;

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

  std::mutex worker_mu;
  std::condition_variable worker_cv;
  int active_workers = 0;

  struct ScopedWorker {
    VexEngine* eng;
    explicit ScopedWorker(VexEngine* e) : eng(e) {
      std::lock_guard<std::mutex> l(eng->worker_mu);
      ++eng->active_workers;
    }
    ~ScopedWorker() {
      std::lock_guard<std::mutex> l(eng->worker_mu);
      --eng->active_workers;
      if (eng->active_workers == 0) {
        eng->worker_cv.notify_all();
      }
    }
  };

  std::mutex err_mu;
  std::string last_error;

  VexEngine(int32_t w, int32_t h, int32_t cache_mb)
      : preview_width(std::max(64, w)),
        preview_height(std::max(64, h)),
        frame_cache(static_cast<size_t>(std::max(32, cache_mb)) * 1024ULL *
                    1024ULL),
        decoder_pool(true) {
    req_preview_w.store(preview_width);
    req_preview_h.store(preview_height);
#if defined(_WIN32)
    render_wakeup_event = CreateEventW(nullptr, FALSE, FALSE, nullptr);
#endif
  }

  ~VexEngine() {
    stop_requested.store(true);
    is_playing.store(false);
#if defined(_WIN32)
    audio_sink.stop();
#endif
    prefetch_queue.shutdown();
    notify_render();
    if (prefetch_thread.joinable()) {
      prefetch_thread.join();
    }
    if (render_thread.joinable()) {
      render_thread.join();
    }
    if (has_host && texture_id >= 0 && host.unregister_texture) {
      host.unregister_texture(host.host_context, texture_id);
      texture_id = -1;
    }
#if defined(_WIN32)
    gpu_compositor.shutdown();
    if (render_wakeup_event) {
      CloseHandle(render_wakeup_event);
      render_wakeup_event = nullptr;
    }
#endif
  }

  void set_error(const std::string& msg) {
    std::lock_guard<std::mutex> lock(err_mu);
    last_error = msg;
  }

  void notify_render() {
#if defined(_WIN32)
    if (render_wakeup_event) {
      SetEvent(render_wakeup_event);
    }
#endif
    cv.notify_all();
    prefetch_queue.notify_waiters();
  }

  std::shared_ptr<const vexumi::TimelineSnapshot> get_snapshot() {
    std::lock_guard<std::mutex> lock(timeline_mu);
    return snapshot_ptr;
  }

  void restart_prefetch_session(int64_t start_frame) {
    auto snap = get_snapshot();
    const uint64_t tl_ver = snap ? snap->version : timeline_version.load();
    const int64_t sz_gen = size_generation.load();
    const int64_t sk_gen = seek_generation.load();
    const int32_t pw = std::max(64, req_preview_w.load());
    const int32_t ph = std::max(64, req_preview_h.load());
    const int32_t fn = std::max(1, fps_num.load());
    const int32_t fd = std::max(1, fps_den.load());
    const int64_t dur = timeline_duration_us.load();

    std::lock_guard<std::mutex> lock(prefetch_cfg_mu);
    const uint64_t new_epoch = prefetch_queue.start_session(start_frame);
    prefetch_cfg.epoch = new_epoch;
    prefetch_cfg.snapshot = std::move(snap);
    prefetch_cfg.timeline_version = tl_ver;
    prefetch_cfg.size_generation = sz_gen;
    prefetch_cfg.seek_generation = sk_gen;
    prefetch_cfg.preview_w = pw;
    prefetch_cfg.preview_h = ph;
    prefetch_cfg.fps_num = fn;
    prefetch_cfg.fps_den = fd;
    prefetch_cfg.duration_us = dur;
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

  template <typename AbortPred>
  void wait_until_deadline_us(int64_t deadline_wall_us,
#if defined(_WIN32)
                              HANDLE high_res_timer,
#endif
                              AbortPred&& abort_pred) {
    while (!abort_pred()) {
      const int64_t rem_us = deadline_wall_us - steady_now_us();
      if (rem_us <= 0) return;

#if defined(_WIN32)
      if (rem_us > 500 && high_res_timer) {
        if (render_wakeup_event) {
          ResetEvent(render_wakeup_event);
          if (abort_pred()) return;
        }
        // Wake ~400us before the exact deadline using the high-resolution
        // waitable timer (0.5ms granularity regardless of system tick),
        // then finish the final sub-millisecond tail with yield().
        const int64_t sleep_us = std::min<int64_t>(rem_us - 400, 100000);
        LARGE_INTEGER due{};
        due.QuadPart = -static_cast<LONGLONG>(sleep_us) * 10LL;
        if (SetWaitableTimer(high_res_timer, &due, 0, nullptr, nullptr,
                             FALSE)) {
          if (render_wakeup_event) {
            HANDLE handles[2] = {high_res_timer, render_wakeup_event};
            WaitForMultipleObjects(2, handles, FALSE, 150);
          } else {
            WaitForSingleObject(high_res_timer, 150);
          }
          continue;
        }
      }
#else
      if (rem_us > 2500) {
        std::unique_lock<std::mutex> lock(cv_mu);
        cv.wait_for(lock, std::chrono::microseconds(rem_us - 2000),
                    [&]() { return abort_pred(); });
        continue;
      }
#endif

      std::this_thread::yield();
    }
  }

  void prefetch_loop() {
    while (!stop_requested.load()) {
      uint64_t job_epoch = 0;
      int64_t frame_idx = 0;
      if (!prefetch_queue.wait_next_job(job_epoch, frame_idx)) {
        break;
      }

      PrefetchConfig cfg;
      {
        std::lock_guard<std::mutex> lock(prefetch_cfg_mu);
        cfg = prefetch_cfg;
      }
      if (cfg.epoch != job_epoch || !cfg.snapshot) {
        continue;
      }

      const int64_t target_us =
          vexumi::frame_index_to_us(frame_idx, cfg.fps_num, cfg.fps_den);
      if (cfg.duration_us > 0 && target_us >= cfg.duration_us) {
        prefetch_queue.mark_eof(job_epoch);
        continue;
      }

      auto is_stale = [&]() -> bool {
        return stop_requested.load() || !is_playing.load() ||
               prefetch_queue.current_epoch() != job_epoch ||
               seek_generation.load() != cfg.seek_generation ||
               timeline_version.load() != cfg.timeline_version ||
               size_generation.load() != cfg.size_generation;
      };
      if (is_stale()) continue;

      const auto dt0 = std::chrono::steady_clock::now();
      std::vector<vexumi::ResolvedLayer> layers;
      {
        ScopedWorker worker_guard(this);
        layers = vexumi::gather_layers_at(
            *cfg.snapshot, target_us, cfg.preview_w, cfg.preview_h,
            decoder_pool, &frame_cache, text_renderer, is_stale,
            /*scale_to_canvas=*/true);
      }
      const auto dt1 = std::chrono::steady_clock::now();
      if (is_stale()) continue;

      PrefetchedFrame pf;
      pf.snapshot = cfg.snapshot;
      pf.layers = std::move(layers);
      pf.timeline_version = cfg.timeline_version;
      pf.size_generation = cfg.size_generation;
      pf.seek_generation = cfg.seek_generation;
      pf.preview_w = cfg.preview_w;
      pf.preview_h = cfg.preview_h;
      pf.decode_elapsed_us =
          std::chrono::duration_cast<std::chrono::microseconds>(dt1 - dt0)
              .count();
      prefetch_queue.push(job_epoch, frame_idx, target_us, std::move(pf));
    }
  }

  void render_loop() {
#if defined(_WIN32)
    HANDLE high_res_timer = nullptr;
#if defined(CREATE_WAITABLE_TIMER_HIGH_RESOLUTION)
    high_res_timer = CreateWaitableTimerExW(
        nullptr, nullptr, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION,
        TIMER_ALL_ACCESS);
#endif
    if (!high_res_timer) {
      high_res_timer = CreateWaitableTimerW(nullptr, TRUE, nullptr);
    }
#endif
    auto last_idle_evict = std::chrono::steady_clock::now();

    while (!stop_requested.load()) {
      if (is_playing.load()) {
        dirty_frame.store(false);
        const uint64_t epoch = prefetch_queue.current_epoch();
        const int64_t dur = timeline_duration_us.load();
        const int64_t start_seek_gen = seek_generation.load();

        vexumi::PlaybackGridStep decision{};
        {
          std::lock_guard<std::mutex> lock(clock_mu);
          if (!playback_grid.active()) {
            const int32_t fn = std::max(1, fps_num.load());
            const int32_t fd = std::max(1, fps_den.load());
            playback_grid.reset(position_us.load(), fn, fd, steady_now_us());
          }
          decision = playback_grid.plan_next_frame(steady_now_us(), dur);
        }

        if (decision.reached_end) {
          auto abort_end_wait = [&]() -> bool {
            return stop_requested.load() || !is_playing.load() ||
                   seek_generation.load() != start_seek_gen;
          };
          wait_until_deadline_us(decision.deadline_wall_us,
#if defined(_WIN32)
                                 high_res_timer,
#endif
                                 abort_end_wait);
          if (!abort_end_wait()) {
            if (decision.skipped_frames > 0) {
              dropped_frames.fetch_add(decision.skipped_frames);
            }
            position_us.store(dur);
            is_playing.store(false);
            {
              std::lock_guard<std::mutex> lock(clock_mu);
              last_play_target_us = dur;
              playback_grid.stop();
            }
            prefetch_queue.stop_session();
#if defined(_WIN32)
            audio_sink.stop();
#endif
            if (frames_rendered.load() == 0) {
              dirty_frame.store(true);
            }
          }
          continue;
        }

        auto abort_pop = [&]() -> bool {
          return stop_requested.load() || !is_playing.load();
        };

        vexumi::BoundedPrefetchQueue<PrefetchedFrame>::Entry entry{};
        if (!prefetch_queue.pop_for_frame(epoch, decision.frame_index, entry,
                                          abort_pop)) {
          std::this_thread::yield();
          continue;
        }

        const auto& pf = entry.payload;
        if (!pf.snapshot) continue;

        const int64_t present_frame_idx = entry.frame_index;
        const int64_t present_target_us = entry.target_us;
        const int64_t total_skipped =
            decision.skipped_frames +
            std::max<int64_t>(0, present_frame_idx - decision.frame_index);

        auto is_stale = [&]() -> bool {
          return stop_requested.load() || !is_playing.load() ||
                 seek_generation.load() != pf.seek_generation ||
                 timeline_version.load() != pf.timeline_version ||
                 size_generation.load() != pf.size_generation;
        };

        auto get_deadline_us = [&]() -> int64_t {
          std::lock_guard<std::mutex> lock(clock_mu);
          return playback_grid.wall_deadline_for_media(present_target_us);
        };

        const auto t0 = std::chrono::steady_clock::now();
        auto work_end = t0;
        bool work_end_recorded = false;
        auto wait_present = [&]() {
          work_end = std::chrono::steady_clock::now();
          work_end_recorded = true;
          const int64_t deadline_us = get_deadline_us();
          wait_until_deadline_us(deadline_us,
#if defined(_WIN32)
                                 high_res_timer,
#endif
                                 is_stale);
        };

        bool rendered = false;
#if defined(_WIN32)
        if (gpu_active.load()) {
          bool resized = false;
          rendered = gpu_compositor.composite_layers(
              pf.layers, pf.preview_w, pf.preview_h, is_stale, &resized,
              pf.snapshot->background_argb, wait_present);
          if (resized) {
            texture_recreations.fetch_add(1);
          }
        }
#endif
        if (!rendered && !gpu_active.load()) {
          if (cpu_compositor.composite_layers(pf.layers, pf.preview_w,
                                              pf.preview_h, pixel_back,
                                              pf.snapshot->background_argb) &&
              !is_stale()) {
            wait_present();
            if (!is_stale()) {
              std::lock_guard<std::mutex> lock(pixel_mu);
              if (!is_stale()) {
                pixel_front.swap(pixel_back);
                pixel_w = pf.preview_w;
                pixel_h = pf.preview_h;
                rendered = true;
              }
            }
          }
        }

        const auto t1 =
            work_end_recorded ? work_end : std::chrono::steady_clock::now();
        const int64_t composite_us =
            std::chrono::duration_cast<std::chrono::microseconds>(t1 - t0)
                .count();
        last_composite_us.store(composite_us);

        if (is_stale()) {
          stale_frames_dropped.fetch_add(1);
          if (!is_playing.load()) {
            dirty_frame.store(true);
          }
        } else if (rendered) {
          position_us.store(present_target_us);
          {
            std::lock_guard<std::mutex> lock(clock_mu);
            playback_grid.commit_frame(present_frame_idx);
            last_play_target_us = present_target_us;
          }
          if (total_skipped > 0) {
            dropped_frames.fetch_add(total_skipped);
          }
          rendered_timeline_version.store(pf.timeline_version);
          hw_decode_active.store(decoder_pool.any_hw_active());
          frames_rendered.fetch_add(1);
          last_decode_us.store(pf.decode_elapsed_us);
          if (is_seeking.load()) {
            last_seek_latency_us.store(pf.decode_elapsed_us + composite_us);
            seek_completed.fetch_add(1);
            is_seeking.store(false);
          }
          if (has_host && texture_id >= 0 && host.mark_frame_available) {
            host.mark_frame_available(host.host_context, texture_id);
          }
        }
        continue;
      }

      bool has_seek_work = false;
      vexumi::SeekRenderJob seek_job{};
      {
        std::lock_guard<std::mutex> lock(seek_mu);
        seek_job = seek_coalescer.begin_render(steady_now_us());
        has_seek_work = seek_job.has_work;
      }

      const bool was_dirty = dirty_frame.exchange(false);
      if (was_dirty || has_seek_work) {
        const int64_t target_us =
            has_seek_work ? seek_job.target_us : position_us.load();
        const bool use_fast_scrub = has_seek_work && seek_job.fast_scrub;
        const uint64_t job_seek_gen = seek_job.generation;
        const int32_t pw = std::max(64, req_preview_w.load());
        const int32_t ph = std::max(64, req_preview_h.load());
        const int64_t render_size_gen = size_generation.load();
        auto snap = get_snapshot();
        const uint64_t render_tl_ver = snap ? snap->version : 0;

        // Last-wins scrubbing and editing: neither a newer seek_generation nor
        // a newer timeline_version discards an already-in-flight frame. The
        // dirty flag schedules the latest snapshot immediately after publish.
        auto is_hard_stale = [&]() -> bool {
          return stop_requested.load() || is_playing.load() ||
                 size_generation.load() != render_size_gen;
        };

        const int64_t job_start_wall_us = steady_now_us();
        auto should_abort_decode = [&]() -> bool {
          if (is_hard_stale()) return true;
          if (!has_seek_work) return false;
          std::lock_guard<std::mutex> lock(seek_mu);
          return seek_coalescer.should_abort_decode(
              job_seek_gen, target_us, job_start_wall_us, steady_now_us());
        };

        const auto t0 = std::chrono::steady_clock::now();
        bool rendered = false;
        bool decode_aborted = false;
        bool frame_is_exact = true;

        std::vector<vexumi::ResolvedLayer> layers;
        {
          ScopedWorker worker_guard(this);
          layers =
              snap ? vexumi::gather_layers_at(
                         *snap, target_us, pw, ph, decoder_pool, &frame_cache,
                         text_renderer, should_abort_decode,
                         /*scale_to_canvas=*/true, use_fast_scrub,
                         &decode_aborted, &frame_is_exact)
                   : std::vector<vexumi::ResolvedLayer>{};
        }

        if (!decode_aborted && !is_hard_stale() && snap) {
#if defined(_WIN32)
          if (gpu_active.load()) {
            bool resized = false;
            rendered = gpu_compositor.composite_layers(
                layers, pw, ph, is_hard_stale, &resized, snap->background_argb);
            if (resized) {
              texture_recreations.fetch_add(1);
            }
          }
#endif
          if (!rendered && !gpu_active.load()) {
            if (cpu_compositor.composite_layers(layers, pw, ph, pixel_back,
                                                snap->background_argb) &&
                !is_hard_stale()) {
              std::lock_guard<std::mutex> lock(pixel_mu);
              if (!is_hard_stale()) {
                pixel_front.swap(pixel_back);
                pixel_w = pw;
                pixel_h = ph;
                rendered = true;
              }
            }
          }
        }

        const auto t1 = std::chrono::steady_clock::now();
        const int64_t render_elapsed_us =
            std::chrono::duration_cast<std::chrono::microseconds>(t1 - t0)
                .count();
        last_composite_us.store(render_elapsed_us);

        if (decode_aborted || is_hard_stale()) {
          stale_frames_dropped.fetch_add(1);
          if (!is_playing.load()) {
            dirty_frame.store(true);
          }
        } else if (rendered) {
          rendered_timeline_version.store(render_tl_ver);
          hw_decode_active.store(decoder_pool.any_hw_active());
          frames_rendered.fetch_add(1);
          last_decode_us.store(render_elapsed_us);
          if (has_host && texture_id >= 0 && host.mark_frame_available) {
            host.mark_frame_available(host.host_context, texture_id);
          }

          const bool tl_superseded = (timeline_version.load() != render_tl_ver);
          if (tl_superseded) {
            dirty_frame.store(true);
          }

          bool more_seek_work = false;
          if (has_seek_work) {
            std::lock_guard<std::mutex> lock(seek_mu);
            more_seek_work = seek_coalescer.finish_render(
                job_seek_gen, target_us, frame_is_exact, true, steady_now_us());
          } else {
            std::lock_guard<std::mutex> lock(seek_mu);
            more_seek_work = seek_coalescer.has_pending_work();
          }
          if (more_seek_work) {
            dirty_frame.store(true);
          } else if (!tl_superseded && is_seeking.load()) {
            last_seek_latency_us.store(render_elapsed_us);
            seek_completed.fetch_add(1);
            is_seeking.store(false);
          }
        }
        continue;
      }

      std::unique_lock<std::mutex> lock(cv_mu);
      const bool woke = cv.wait_for(lock, std::chrono::milliseconds(100), [this]() {
        if (stop_requested.load() || is_playing.load() || dirty_frame.load()) {
          return true;
        }
        std::lock_guard<std::mutex> sl(seek_mu);
        return seek_coalescer.has_pending_work();
      });
      lock.unlock();
      if (!woke && !stop_requested.load() && !is_playing.load()) {
        const auto now = std::chrono::steady_clock::now();
        if (now - last_idle_evict >= std::chrono::seconds(2)) {
          last_idle_evict = now;
          decoder_pool.evict_idle(now, /*keep_most_recent=*/true);
        }
      }
    }

#if defined(_WIN32)
    if (high_res_timer) {
      CloseHandle(high_res_timer);
    }
#endif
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

  eng->prefetch_thread = std::thread(&VexEngine::prefetch_loop, eng);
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
  const int32_t prev_w = engine->req_preview_w.load();
  const int32_t prev_h = engine->req_preview_h.load();
  if (prev_w == clamped_w && prev_h == clamped_h) {
    return;
  }
  engine->req_preview_w.store(clamped_w);
  engine->req_preview_h.store(clamped_h);
  engine->size_generation.fetch_add(1);
  if (clamped_w < prev_w || clamped_h < prev_h) {
    // Drop cached larger-resolution frames immediately when stepping down
    // preview quality (e.g. 4K Full -> 1/2) so RAM drops right away.
    engine->frame_cache.clear();
  }
  if (engine->is_playing.load()) {
    int64_t next_frame = 0;
    {
      std::lock_guard<std::mutex> lock(engine->clock_mu);
      next_frame = engine->playback_grid.next_frame_index();
    }
    engine->restart_prefetch_session(next_frame);
  }
  engine->dirty_frame.store(true);
  engine->notify_render();
}

extern "C" VEXUMI_API void vex_engine_release_project_resources(
    VexEngine* engine) {
  if (!engine) return;
  engine->is_playing.store(false);
  engine->prefetch_queue.stop_session();
#if defined(_WIN32)
  engine->audio_sink.stop();
#endif
  {
    std::lock_guard<std::mutex> lock(engine->clock_mu);
    engine->playback_grid.stop();
    engine->play_anchor_us = 0;
    engine->last_play_target_us = 0;
    engine->audio_base_samples = 0;
    engine->audio_last_chunk_frames = 0;
    engine->audio_clock_engaged = false;
  }
  {
    std::lock_guard<std::mutex> lock(engine->timeline_mu);
    auto empty_snap = std::make_shared<vexumi::TimelineSnapshot>();
    const uint64_t next_ver = engine->timeline_version.fetch_add(1) + 1;
    empty_snap->version = next_ver;
    engine->snapshot_ptr = std::move(empty_snap);
    engine->last_timeline_json.clear();
    engine->last_timeline_json.shrink_to_fit();
    engine->timeline_duration_us.store(0);
  }
  {
    std::lock_guard<std::mutex> lock(engine->prefetch_cfg_mu);
    engine->prefetch_cfg.snapshot.reset();
  }
  {
    std::lock_guard<std::mutex> lock(engine->seek_mu);
    engine->seek_coalescer.reset(0);
  }
  engine->position_us.store(0);
  engine->is_seeking.store(false);
  engine->dirty_frame.store(false);
  engine->seek_generation.fetch_add(1);
  engine->size_generation.fetch_add(1);
  engine->req_preview_w.store(64);
  engine->req_preview_h.store(64);
  engine->notify_render();

  // Wait for any in-flight decode/gather pass to drop its decoder references
  // so decoder_pool.clear() deterministically frees the shared D3D11VA device.
  {
    std::unique_lock<std::mutex> lock(engine->worker_mu);
    engine->worker_cv.wait_for(lock, std::chrono::seconds(2), [engine]() {
      return engine->active_workers == 0;
    });
  }

  engine->frame_cache.clear();
  engine->decoder_pool.clear();
  engine->text_renderer.clear_cache();
  engine->hw_decode_active.store(false);

  {
    std::lock_guard<std::mutex> lock(engine->pixel_mu);
    std::vector<uint8_t>().swap(engine->pixel_front);
    std::vector<uint8_t>().swap(engine->pixel_back);
    engine->pixel_w = 0;
    engine->pixel_h = 0;
  }

#if defined(_WIN32)
  if (engine->gpu_active.load()) {
    engine->gpu_compositor.release_project_resources();
  }
  _heapmin();
#endif
}

extern "C" VEXUMI_API void vex_engine_trim_for_export(VexEngine* engine) {
  if (!engine) return;
  engine->is_playing.store(false);
  engine->prefetch_queue.stop_session();
#if defined(_WIN32)
  engine->audio_sink.stop();
#endif
  {
    std::lock_guard<std::mutex> lock(engine->clock_mu);
    engine->playback_grid.stop();
  }
  engine->dirty_frame.store(false);
  engine->seek_generation.fetch_add(1);
  engine->notify_render();

  {
    std::unique_lock<std::mutex> lock(engine->worker_mu);
    engine->worker_cv.wait_for(lock, std::chrono::seconds(2), [engine]() {
      return engine->active_workers == 0;
    });
  }

  engine->frame_cache.clear();
  engine->decoder_pool.clear();
  engine->text_renderer.clear_cache();
  engine->hw_decode_active.store(false);
#if defined(_WIN32)
  if (engine->gpu_active.load()) {
    engine->gpu_compositor.trim_transient_resources();
  }
  _heapmin();
#endif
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
  auto parsed = std::make_shared<vexumi::TimelineSnapshot>();
  std::string err;
  if (!vexumi::TimelineSnapshot::parse_from_json(timeline_json, *parsed, err)) {
    engine->set_error(err);
    return false;
  }
  std::vector<std::string> active_clip_ids;
  std::unordered_set<std::string> active_paths;
  active_clip_ids.reserve(parsed->clips.size());
  for (const auto& c : parsed->clips) {
    if (!c.id.empty()) {
      active_clip_ids.push_back(c.id);
    }
    if (!c.source_path.empty()) {
      active_paths.insert(c.source_path);
    }
    if (!c.audio_source_path.empty()) {
      active_paths.insert(c.audio_source_path);
    }
  }
  engine->decoder_pool.sync_active_media(active_clip_ids, active_paths);

  const int32_t new_fn = std::max(1, parsed->fps_num);
  const int32_t new_fd = std::max(1, parsed->fps_den);
  {
    std::lock_guard<std::mutex> lock(engine->timeline_mu);
    const uint64_t next_ver = engine->timeline_version.fetch_add(1) + 1;
    parsed->version = next_ver;
    engine->last_timeline_json = timeline_json;
    engine->timeline_duration_us.store(parsed->total_duration_us);
    engine->fps_num.store(new_fn);
    engine->fps_den.store(new_fd);
    engine->playback_master_gain.store(parsed->master_gain,
                                       std::memory_order_relaxed);
    engine->snapshot_ptr = std::move(parsed);
  }
  if (engine->is_playing.load()) {
    int64_t next_frame = 0;
    {
      std::lock_guard<std::mutex> lock(engine->clock_mu);
      if (engine->playback_grid.active() &&
          (engine->playback_grid.fps_num() != new_fn ||
           engine->playback_grid.fps_den() != new_fd)) {
        const int64_t now_us = steady_now_us();
        const int64_t media_us = engine->playback_grid.media_time_at(now_us);
        engine->playback_grid.reset(media_us, new_fn, new_fd, now_us);
      }
      next_frame = engine->playback_grid.next_frame_index();
    }
    engine->restart_prefetch_session(next_frame);
  }
  engine->dirty_frame.store(true);
  engine->notify_render();
  return true;
}

extern "C" VEXUMI_API bool vex_engine_preview_clip_geometry(
    VexEngine* engine,
    const char* clip_id,
    const double geometry[8]) {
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
    if (!engine->snapshot_ptr) return false;
    auto copy = std::make_shared<vexumi::TimelineSnapshot>(*engine->snapshot_ptr);
    auto clip = std::find_if(
        copy->clips.begin(), copy->clips.end(),
        [clip_id](const vexumi::TimelineClip& c) { return c.id == clip_id; });
    if (clip == copy->clips.end() || !clip->placement.enabled) return false;
    clip->crop = {geometry[0], geometry[1], geometry[2], geometry[3]};
    clip->placement.x = geometry[4];
    clip->placement.y = geometry[5];
    clip->placement.width = geometry[6];
    clip->placement.height = geometry[7];
    // Let the current frame finish while dragging. The dirty flag schedules
    // the newest geometry without starving preview during rapid edits.
    engine->snapshot_ptr = std::move(copy);
    engine->last_timeline_json.clear();
  }
  if (engine->is_playing.load()) {
    int64_t next_frame = 0;
    {
      std::lock_guard<std::mutex> lock(engine->clock_mu);
      next_frame = engine->playback_grid.next_frame_index();
    }
    engine->restart_prefetch_session(next_frame);
  }
  engine->dirty_frame.store(true);
  engine->notify_render();
  return true;
}

extern "C" VEXUMI_API bool vex_engine_preview_clip_transform(
    VexEngine* engine,
    const char* clip_id,
    const double transform[6]) {
  if (!engine || !clip_id || !transform) return false;
  for (size_t i = 0; i < 6; ++i) {
    if (!std::isfinite(transform[i])) {
      return false;
    }
  }
  {
    std::lock_guard<std::mutex> lock(engine->timeline_mu);
    if (!engine->snapshot_ptr) return false;
    auto copy =
        std::make_shared<vexumi::TimelineSnapshot>(*engine->snapshot_ptr);
    auto clip = std::find_if(
        copy->clips.begin(), copy->clips.end(),
        [clip_id](const vexumi::TimelineClip& c) { return c.id == clip_id; });
    if (clip == copy->clips.end()) return false;
    clip->transform.pos_x = transform[0];
    clip->transform.pos_y = transform[1];
    clip->transform.scale_x = transform[2];
    clip->transform.scale_y = transform[3];
    clip->transform.rotation_deg = transform[4];
    clip->transform.opacity = transform[5];
    // Keep timeline_version unchanged so any in-flight render finishes instead
    // of being discarded; dirty_frame schedules the newest transform next.
    engine->snapshot_ptr = std::move(copy);
    engine->last_timeline_json.clear();
  }
  if (engine->is_playing.load()) {
    int64_t next_frame = 0;
    {
      std::lock_guard<std::mutex> lock(engine->clock_mu);
      next_frame = engine->playback_grid.next_frame_index();
    }
    engine->restart_prefetch_session(next_frame);
  }
  engine->dirty_frame.store(true);
  engine->notify_render();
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

  const int32_t fn = std::max(1, engine->fps_num.load());
  const int32_t fd = std::max(1, engine->fps_den.load());
  const int64_t now_us = steady_now_us();
  int64_t start_frame = 0;
  {
    std::lock_guard<std::mutex> lock(engine->clock_mu);
    engine->playback_grid.reset(cur, fn, fd, now_us);
    start_frame = engine->playback_grid.next_frame_index();
    engine->play_anchor_us = cur;
    engine->last_play_target_us = cur;
    engine->audio_base_samples = 0;
    engine->audio_last_chunk_frames = 0;
    engine->audio_clock_engaged = false;
  }
  engine->audio_clock_drift_ms.store(0.0, std::memory_order_relaxed);
  {
    std::lock_guard<std::mutex> lock(engine->seek_mu);
    engine->seek_coalescer.reset(cur);
  }
  // Set is_playing before starting the prefetch session so prefetch_thread
  // never observes !is_playing and prematurely discards jobs to EOF.
  engine->is_playing.store(true);
  engine->restart_prefetch_session(start_frame);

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
      const int64_t pull_wall_us = steady_now_us();
      if (!engine->audio_clock_engaged) {
        const int64_t handoff_us =
            engine->playback_grid.media_time_at(pull_wall_us);
        engine->play_anchor_us = handoff_us;
        engine->last_play_target_us = handoff_us;
        engine->audio_base_samples = 0;
        engine->audio_last_chunk_frames = frame_count;
        engine->audio_clock_engaged = true;
        block_us = handoff_us;
      } else {
        engine->audio_base_samples += engine->audio_last_chunk_frames;
        engine->audio_last_chunk_frames = frame_count;
        block_us = engine->play_anchor_us +
                   (engine->audio_base_samples * 1000000LL) /
                       vexumi::AudioMixer::kSampleRate;
        engine->playback_grid.sync_audio_clock(block_us, pull_wall_us);
        engine->audio_clock_drift_ms.store(
            engine->playback_grid.last_drift_ms(), std::memory_order_relaxed);
      }
    }

    auto snap = engine->get_snapshot();
    if (!snap) {
      std::memset(out, 0, static_cast<size_t>(frame_count) * 8);
      return;
    }
    vexumi::TimelineSnapshot mix_snap = *snap;
    mix_snap.master_gain =
        engine->playback_master_gain.load(std::memory_order_relaxed);
    engine->audio_mixer.mix_block(
        mix_snap, block_us, frame_count, engine->decoder_pool, out,
        engine->monitor_gain.load(std::memory_order_relaxed), true);
  });
#endif

  engine->notify_render();
}

extern "C" VEXUMI_API void vex_engine_pause(VexEngine* engine) {
  if (!engine) return;
  engine->is_playing.store(false);
  engine->prefetch_queue.stop_session();
#if defined(_WIN32)
  engine->audio_sink.stop();
#endif
  {
    std::lock_guard<std::mutex> lock(engine->clock_mu);
    engine->playback_grid.stop();
  }
  engine->dirty_frame.store(true);
  engine->notify_render();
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

  const int32_t fn = std::max(1, engine->fps_num.load());
  const int32_t fd = std::max(1, engine->fps_den.load());
  const int64_t now_us = steady_now_us();
  {
    std::lock_guard<std::mutex> lock(engine->seek_mu);
    engine->seek_coalescer.request_seek(clamped, now_us);
  }
  int64_t start_frame = vexumi::us_to_frame_index(clamped, fn, fd);
  {
    std::lock_guard<std::mutex> lock(engine->clock_mu);
    engine->play_anchor_us = clamped;
    engine->last_play_target_us = clamped;
    engine->audio_base_samples = 0;
    engine->audio_last_chunk_frames = 0;
    engine->audio_clock_engaged = false;
    if (engine->is_playing.load()) {
      engine->playback_grid.reset(clamped, fn, fd, now_us);
      start_frame = engine->playback_grid.next_frame_index();
    }
  }
  if (engine->is_playing.load()) {
    engine->restart_prefetch_session(start_frame);
  }
  engine->dirty_frame.store(true);
  engine->notify_render();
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
  out_state->audio_clock_drift_ms =
      engine->audio_clock_drift_ms.load(std::memory_order_relaxed);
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
  auto snap = engine->get_snapshot();
  if (!snap) return false;
  std::vector<uint8_t> buf;
  if (!engine->cpu_compositor.render_frame(*snap, timestamp_us, width, height,
                                           engine->decoder_pool,
                                           &engine->frame_cache,
                                           engine->text_renderer, buf)) {
    return false;
  }
  std::memcpy(out_bgra, buf.data(), buf.size());
  return true;
}
