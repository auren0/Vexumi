#include "media_decoder.hpp"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstring>

#if defined(_WIN32)
#include <d3d11.h>
#include <d3d11_4.h>
#endif

extern "C" {
#include <libavcodec/avcodec.h>
#include <libavcodec/packet.h>
#include <libavformat/avformat.h>
#include <libavutil/avutil.h>
#include <libavutil/channel_layout.h>
#include <libavutil/display.h>
#include <libavutil/hwcontext.h>
#if defined(_WIN32)
#include <libavutil/hwcontext_d3d11va.h>
#endif
#include <libavutil/imgutils.h>
#include <libavutil/opt.h>
#include <libswresample/swresample.h>
#include <libswscale/swscale.h>
}

#include "rational_time.hpp"

namespace vexumi {

struct SharedD3D11VaDevice {
#if defined(_WIN32)
  AVBufferRef* hw_device_ctx = nullptr;
  ID3D11Device* d3d11_device = nullptr;
  bool multithread_protected = false;

  ~SharedD3D11VaDevice() {
    if (hw_device_ctx) {
      av_buffer_unref(&hw_device_ctx);
    }
  }

  bool is_lost() const {
    if (!d3d11_device) return true;
    return d3d11_device->GetDeviceRemovedReason() != S_OK;
  }
#endif
};

namespace {

#if defined(_WIN32)
class SharedD3D11VaDeviceManager {
 public:
  static SharedD3D11VaDeviceManager& instance() {
    static SharedD3D11VaDeviceManager mgr;
    return mgr;
  }

  std::shared_ptr<SharedD3D11VaDevice> acquire() {
    std::lock_guard<std::mutex> lock(mu_);
    if (force_unavailable_.load(std::memory_order_acquire)) {
      return nullptr;
    }
    if (auto existing = weak_.lock()) {
      if (!existing->is_lost()) {
        return existing;
      }
      weak_.reset();
    }

    AVBufferRef* raw_ctx = nullptr;
    if (av_hwdevice_ctx_create(&raw_ctx, AV_HWDEVICE_TYPE_D3D11VA, nullptr,
                               nullptr, 0) < 0 ||
        !raw_ctx) {
      return nullptr;
    }

    auto* dev_ctx = reinterpret_cast<AVHWDeviceContext*>(raw_ctx->data);
    auto* d3d_ctx =
        dev_ctx ? static_cast<AVD3D11VADeviceContext*>(dev_ctx->hwctx)
                : nullptr;
    if (!d3d_ctx || !d3d_ctx->device ||
        d3d_ctx->device->GetDeviceRemovedReason() != S_OK) {
      av_buffer_unref(&raw_ctx);
      return nullptr;
    }

    bool mt_protected = false;
    ID3D11Multithread* mt = nullptr;
    if (SUCCEEDED(d3d_ctx->device->QueryInterface(
            __uuidof(ID3D11Multithread), reinterpret_cast<void**>(&mt))) &&
        mt) {
      mt->SetMultithreadProtected(TRUE);
      mt_protected = (mt->GetMultithreadProtected() == TRUE);
      mt->Release();
    } else if (d3d_ctx->device_context &&
               SUCCEEDED(d3d_ctx->device_context->QueryInterface(
                   __uuidof(ID3D11Multithread),
                   reinterpret_cast<void**>(&mt))) &&
               mt) {
      mt->SetMultithreadProtected(TRUE);
      mt_protected = (mt->GetMultithreadProtected() == TRUE);
      mt->Release();
    }
    if (!mt_protected) {
      ID3D10Multithread* mt10 = nullptr;
      if (SUCCEEDED(d3d_ctx->device->QueryInterface(
              __uuidof(ID3D10Multithread),
              reinterpret_cast<void**>(&mt10))) &&
          mt10) {
        mt10->SetMultithreadProtected(TRUE);
        mt_protected = (mt10->GetMultithreadProtected() == TRUE);
        mt10->Release();
      }
    }
    if (!mt_protected) {
      av_buffer_unref(&raw_ctx);
      return nullptr;
    }

    auto holder = std::make_shared<SharedD3D11VaDevice>();
    holder->hw_device_ctx = raw_ctx;
    holder->d3d11_device = d3d_ctx->device;
    holder->multithread_protected = true;
    weak_ = holder;
    return holder;
  }

  void invalidate(const std::shared_ptr<SharedD3D11VaDevice>& bad) {
    std::lock_guard<std::mutex> lock(mu_);
    if (!bad || weak_.lock() == bad) {
      weak_.reset();
    }
  }

  bool has_live() {
    std::lock_guard<std::mutex> lock(mu_);
    return !weak_.expired();
  }

  void set_force_unavailable(bool unavailable) {
    force_unavailable_.store(unavailable, std::memory_order_release);
    if (unavailable) {
      std::lock_guard<std::mutex> lock(mu_);
      weak_.reset();
    }
  }

  bool is_force_unavailable() const {
    return force_unavailable_.load(std::memory_order_acquire);
  }

 private:
  std::mutex mu_;
  std::weak_ptr<SharedD3D11VaDevice> weak_;
  std::atomic<bool> force_unavailable_{false};
};
#endif

void compute_scaled_size(int32_t src_w,
                         int32_t src_h,
                         int32_t max_w,
                         int32_t max_h,
                         int32_t* out_w,
                         int32_t* out_h) {
  if (src_w <= 0 || src_h <= 0 || max_w <= 0 || max_h <= 0 ||
      (src_w <= max_w && src_h <= max_h)) {
    *out_w = src_w;
    *out_h = src_h;
    return;
  }
  const double scale =
      std::min(static_cast<double>(max_w) / static_cast<double>(src_w),
               static_cast<double>(max_h) / static_cast<double>(src_h));
  *out_w = std::max<int32_t>(1, static_cast<int32_t>(std::lround(src_w * scale)));
  *out_h = std::max<int32_t>(1, static_cast<int32_t>(std::lround(src_h * scale)));
}

int32_t get_stream_rotation_deg(const AVStream* stream) {
  if (!stream || !stream->codecpar) return 0;
  const AVPacketSideData* sd = av_packet_side_data_get(
      stream->codecpar->coded_side_data, stream->codecpar->nb_coded_side_data,
      AV_PKT_DATA_DISPLAYMATRIX);
  if (!sd || sd->size < 9 * sizeof(int32_t)) return 0;
  double theta = -av_display_rotation_get(reinterpret_cast<const int32_t*>(sd->data));
  if (std::isnan(theta)) return 0;
  int deg = static_cast<int>(std::llround(theta)) % 360;
  if (deg < 0) deg += 360;
  if (std::abs(deg - 90) <= 2) return 90;
  if (std::abs(deg - 180) <= 2) return 180;
  if (std::abs(deg - 270) <= 2) return 270;
  return 0;
}

std::shared_ptr<BgraFrame> rotate_bgra_frame(const uint8_t* src,
                                             int32_t src_w,
                                             int32_t src_h,
                                             int32_t src_stride,
                                             int32_t rotation_deg,
                                             int64_t pts_us) {
  auto out = std::make_shared<BgraFrame>();
  out->pts_us = pts_us;
  if (rotation_deg == 90 || rotation_deg == 270) {
    out->width = src_h;
    out->height = src_w;
  } else {
    out->width = src_w;
    out->height = src_h;
  }
  out->pixels.resize(static_cast<size_t>(out->width) *
                     static_cast<size_t>(out->height) * 4);
  const uint32_t* s32 = reinterpret_cast<const uint32_t*>(src);
  const int32_t s_pitch = src_stride / 4;
  uint32_t* d32 = reinterpret_cast<uint32_t*>(out->pixels.data());

  if (rotation_deg == 0) {
    for (int32_t y = 0; y < src_h; ++y) {
      std::memcpy(out->pixels.data() + static_cast<size_t>(y) * src_w * 4,
                  src + static_cast<size_t>(y) * src_stride,
                  static_cast<size_t>(src_w) * 4);
    }
  } else if (rotation_deg == 90) {
    for (int32_t y = 0; y < src_h; ++y) {
      for (int32_t x = 0; x < src_w; ++x) {
        int32_t dx = src_h - 1 - y;
        int32_t dy = x;
        d32[dy * out->width + dx] = s32[y * s_pitch + x];
      }
    }
  } else if (rotation_deg == 180) {
    for (int32_t y = 0; y < src_h; ++y) {
      for (int32_t x = 0; x < src_w; ++x) {
        int32_t dx = src_w - 1 - x;
        int32_t dy = src_h - 1 - y;
        d32[dy * out->width + dx] = s32[y * s_pitch + x];
      }
    }
  } else if (rotation_deg == 270) {
    for (int32_t y = 0; y < src_h; ++y) {
      for (int32_t x = 0; x < src_w; ++x) {
        int32_t dx = y;
        int32_t dy = src_w - 1 - x;
        d32[dy * out->width + dx] = s32[y * s_pitch + x];
      }
    }
  }
  return out;
}

#if defined(_WIN32)
enum AVPixelFormat get_d3d11_format(AVCodecContext* /*ctx*/,
                                    const enum AVPixelFormat* pix_fmts) {
  for (const enum AVPixelFormat* p = pix_fmts; *p != AV_PIX_FMT_NONE; ++p) {
    if (*p == AV_PIX_FMT_D3D11) {
      return *p;
    }
  }
  return pix_fmts[0];
}
#endif

}  // namespace

VideoSourceDecoder::VideoSourceDecoder(std::string path,
                                       bool is_image,
                                       bool enable_hw_accel,
                                       int32_t max_sw_threads)
    : path_(std::move(path)),
      is_image_(is_image),
      enable_hw_accel_(enable_hw_accel),
      max_sw_threads_(max_sw_threads) {
  if (enable_hw_accel_ && !is_image_) {
    if (!open_internal(true)) {
      close_internal();
      open_internal(false);
    }
  } else {
    open_internal(false);
  }
}

VideoSourceDecoder::~VideoSourceDecoder() {
  std::lock_guard<std::mutex> lock(mu_);
  close_internal();
}

void* VideoSourceDecoder::hw_device_ptr() const {
#if defined(_WIN32)
  return shared_hw_device_ ? static_cast<void*>(shared_hw_device_->d3d11_device)
                           : nullptr;
#else
  return nullptr;
#endif
}

bool VideoSourceDecoder::is_hw_multithread_protected() const {
#if defined(_WIN32)
  return shared_hw_device_ && shared_hw_device_->multithread_protected;
#else
  return false;
#endif
}

bool VideoSourceDecoder::is_shared_hw_device_lost() const {
#if defined(_WIN32)
  if (!shared_hw_device_) return false;
  return SharedD3D11VaDeviceManager::instance().is_force_unavailable() ||
         shared_hw_device_->is_lost();
#else
  return false;
#endif
}

bool VideoSourceDecoder::fallback_to_software(int64_t seek_target_us) {
#if defined(_WIN32)
  if (shared_hw_device_ && shared_hw_device_->is_lost()) {
    SharedD3D11VaDeviceManager::instance().invalidate(shared_hw_device_);
  }
#endif
  close_internal();
  if (!open_internal(false)) {
    return false;
  }
  AVStream* vs = fmt_ctx_->streams[video_stream_idx_];
  const int64_t seek_ts =
      us_to_pts(std::max<int64_t>(0, seek_target_us), vs->time_base);
  av_seek_frame(fmt_ctx_, video_stream_idx_, seek_ts, AVSEEK_FLAG_BACKWARD);
  avcodec_flush_buffers(codec_ctx_);
  decoder_draining_ = false;
  last_decoded_pts_us_ = -1;
  last_frame_.reset();
  return true;
}

void VideoSourceDecoder::close_internal() {
  if (sws_ctx_) {
    sws_freeContext(sws_ctx_);
    sws_ctx_ = nullptr;
  }
  sws_src_w_ = 0;
  sws_src_h_ = 0;
  sws_dst_w_ = 0;
  sws_dst_h_ = 0;
  sws_src_fmt_ = -1;
  sws_temp_.clear();
  if (pkt_) av_packet_free(&pkt_);
  if (best_raw_frame_) av_frame_free(&best_raw_frame_);
  if (dec_frame_) av_frame_free(&dec_frame_);
  if (hw_xfer_frame_) av_frame_free(&hw_xfer_frame_);
  if (codec_ctx_) avcodec_free_context(&codec_ctx_);
  if (hw_device_ctx_) av_buffer_unref(&hw_device_ctx_);
  shared_hw_device_.reset();
  if (fmt_ctx_) avformat_close_input(&fmt_ctx_);
  opened_ = false;
  decoder_draining_ = false;
}

bool VideoSourceDecoder::open_internal(bool try_hw) {
  if (avformat_open_input(&fmt_ctx_, path_.c_str(), nullptr, nullptr) < 0) {
    return false;
  }
  if (avformat_find_stream_info(fmt_ctx_, nullptr) < 0) {
    return false;
  }
  const AVCodec* dec = nullptr;
  video_stream_idx_ =
      av_find_best_stream(fmt_ctx_, AVMEDIA_TYPE_VIDEO, -1, -1, &dec, 0);
  if (video_stream_idx_ < 0 || !dec) {
    return false;
  }

  AVStream* vs = fmt_ctx_->streams[video_stream_idx_];
  rotation_deg_ = get_stream_rotation_deg(vs);
  out_width_ = vs->codecpar->width;
  out_height_ = vs->codecpar->height;
  if (rotation_deg_ == 90 || rotation_deg_ == 270) {
    std::swap(out_width_, out_height_);
  }

  AVRational fr = (vs->avg_frame_rate.num > 0 && vs->avg_frame_rate.den > 0)
                      ? vs->avg_frame_rate
                      : vs->r_frame_rate;
  if (fr.num > 0 && fr.den > 0) {
    frame_duration_us_ = std::clamp<int64_t>(
        (1000000LL * fr.den) / fr.num, int64_t{8000}, int64_t{100000});
  } else {
    frame_duration_us_ = 33333;
  }

  if (fmt_ctx_->duration != AV_NOPTS_VALUE && fmt_ctx_->duration > 0) {
    duration_us_ = av_rescale_q(fmt_ctx_->duration, AV_TIME_BASE_Q,
                                AVRational{1, 1000000});
  } else if (vs->duration != AV_NOPTS_VALUE && vs->duration > 0) {
    duration_us_ = pts_to_us(vs->duration, vs->time_base);
  }

  codec_ctx_ = avcodec_alloc_context3(dec);
  if (!codec_ctx_) return false;
  if (avcodec_parameters_to_context(codec_ctx_, vs->codecpar) < 0) return false;
  // For D3D11VA hardware decode, cap FFmpeg frame-threading to 4 threads
  // instead of auto (16 on 16-thread CPUs): avoids allocating ~12 extra 4K
  // NV12 surface arrays (~500 MB RAM) while still overlapping NVDEC decode
  // with CPU transfer + sws_scale to sustain 4K60 0-drop playback.
  codec_ctx_->thread_count =
      is_image_ ? 1 : (try_hw ? 4 : (max_sw_threads_ > 0 ? max_sw_threads_ : 0));

#if defined(_WIN32)
  if (try_hw) {
    auto shared = SharedD3D11VaDeviceManager::instance().acquire();
    if (shared && shared->hw_device_ctx) {
      AVBufferRef* ref1 = av_buffer_ref(shared->hw_device_ctx);
      AVBufferRef* ref2 = ref1 ? av_buffer_ref(shared->hw_device_ctx) : nullptr;
      if (ref1 && ref2) {
        shared_hw_device_ = std::move(shared);
        hw_device_ctx_ = ref1;
        codec_ctx_->hw_device_ctx = ref2;
        codec_ctx_->get_format = get_d3d11_format;
      } else {
        if (ref1) av_buffer_unref(&ref1);
        if (ref2) av_buffer_unref(&ref2);
      }
    }
  }
#else
  (void)try_hw;
#endif

  if (avcodec_open2(codec_ctx_, dec, nullptr) < 0) {
    return false;
  }

  dec_frame_ = av_frame_alloc();
  best_raw_frame_ = av_frame_alloc();
  hw_xfer_frame_ = av_frame_alloc();
  pkt_ = av_packet_alloc();
  if (!dec_frame_ || !best_raw_frame_ || !hw_xfer_frame_ || !pkt_) return false;

  decoder_draining_ = false;
  opened_ = true;
  return true;
}

std::shared_ptr<BgraFrame> VideoSourceDecoder::convert_avframe_to_bgra(
    AVFrame* src_frame,
    int64_t pts_us,
    int32_t max_width,
    int32_t max_height,
    bool* out_hw_transfer_failed) {
  if (out_hw_transfer_failed) *out_hw_transfer_failed = false;
  AVFrame* sw_src = src_frame;
  if (src_frame->format == AV_PIX_FMT_D3D11 ||
      src_frame->hw_frames_ctx != nullptr) {
    av_frame_unref(hw_xfer_frame_);
    if (av_hwframe_transfer_data(hw_xfer_frame_, src_frame, 0) < 0) {
      if (out_hw_transfer_failed) *out_hw_transfer_failed = true;
      return nullptr;
    }
    sw_src = hw_xfer_frame_;
  }

  const int w = sw_src->width;
  const int h = sw_src->height;
  const auto pix_fmt = static_cast<AVPixelFormat>(sw_src->format);
  if (w <= 0 || h <= 0 || pix_fmt == AV_PIX_FMT_NONE) return nullptr;

  const bool swapped = (rotation_deg_ == 90 || rotation_deg_ == 270);
  const int32_t orient_w = swapped ? h : w;
  const int32_t orient_h = swapped ? w : h;
  int32_t target_orient_w = orient_w;
  int32_t target_orient_h = orient_h;
  compute_scaled_size(orient_w, orient_h, max_width, max_height,
                      &target_orient_w, &target_orient_h);
  const int dst_w = swapped ? target_orient_h : target_orient_w;
  const int dst_h = swapped ? target_orient_w : target_orient_h;

  if (!sws_ctx_ || sws_src_w_ != w || sws_src_h_ != h ||
      sws_dst_w_ != dst_w || sws_dst_h_ != dst_h ||
      sws_src_fmt_ != sw_src->format) {
    sws_ctx_ = sws_getCachedContext(sws_ctx_, w, h, pix_fmt, dst_w, dst_h,
                                    AV_PIX_FMT_BGRA, SWS_BILINEAR, nullptr,
                                    nullptr, nullptr);
    sws_src_w_ = w;
    sws_src_h_ = h;
    sws_dst_w_ = dst_w;
    sws_dst_h_ = dst_h;
    sws_src_fmt_ = sw_src->format;
  }
  if (!sws_ctx_) return nullptr;

  if (rotation_deg_ == 0) {
    auto out = std::make_shared<BgraFrame>();
    out->pts_us = pts_us;
    out->width = dst_w;
    out->height = dst_h;
    out->pixels.resize(static_cast<size_t>(dst_w) * static_cast<size_t>(dst_h) *
                       4);
    uint8_t* dst_data[4] = {out->pixels.data(), nullptr, nullptr, nullptr};
    int dst_linesize[4] = {dst_w * 4, 0, 0, 0};
    sws_scale(sws_ctx_, sw_src->data, sw_src->linesize, 0, h, dst_data,
              dst_linesize);
    return out;
  }

  const size_t temp_bytes =
      static_cast<size_t>(dst_w) * static_cast<size_t>(dst_h) * 4;
  if (sws_temp_.size() != temp_bytes) {
    sws_temp_.resize(temp_bytes);
  }
  uint8_t* dst_data[4] = {sws_temp_.data(), nullptr, nullptr, nullptr};
  int dst_linesize[4] = {dst_w * 4, 0, 0, 0};
  sws_scale(sws_ctx_, sw_src->data, sw_src->linesize, 0, h, dst_data,
            dst_linesize);

  return rotate_bgra_frame(sws_temp_.data(), dst_w, dst_h, dst_w * 4,
                           rotation_deg_, pts_us);
}

std::shared_ptr<const BgraFrame> VideoSourceDecoder::decode_frame_at(
    int64_t target_us,
    FrameCache* cache,
    int32_t max_width,
    int32_t max_height) {
  VideoDecodeOptions opts{};
  opts.max_width = max_width;
  opts.max_height = max_height;
  return decode_frame_with_options(target_us, cache, opts);
}

std::shared_ptr<const BgraFrame> VideoSourceDecoder::decode_frame_with_options(
    int64_t target_us,
    FrameCache* cache,
    const VideoDecodeOptions& options) {
  if (options.out_aborted) *options.out_aborted = false;
  if (options.out_is_exact) *options.out_is_exact = true;

  std::lock_guard<std::mutex> lock(mu_);
  if (!opened_) return nullptr;

  const int32_t max_width = options.max_width;
  const int32_t max_height = options.max_height;
  const bool fast_scrub = options.fast_scrub;

  if (is_image_) {
    if (static_image_frame_) return static_image_frame_;
    avcodec_flush_buffers(codec_ctx_);
    while (av_read_frame(fmt_ctx_, pkt_) >= 0) {
      if (pkt_->stream_index == video_stream_idx_) {
        if (avcodec_send_packet(codec_ctx_, pkt_) >= 0) {
          if (avcodec_receive_frame(codec_ctx_, dec_frame_) >= 0) {
            static_image_frame_ = convert_avframe_to_bgra(dec_frame_, 0, 0, 0);
            av_frame_unref(dec_frame_);
            av_packet_unref(pkt_);
            break;
          }
        }
      }
      av_packet_unref(pkt_);
    }
    if (!static_image_frame_) {
      avcodec_send_packet(codec_ctx_, nullptr);
      if (avcodec_receive_frame(codec_ctx_, dec_frame_) >= 0) {
        static_image_frame_ = convert_avframe_to_bgra(dec_frame_, 0, 0, 0);
        av_frame_unref(dec_frame_);
      }
    }
    if (static_image_frame_) {
      // Static image is fully cached in BGRA; release FFmpeg/sws contexts now.
      close_internal();
      opened_ = true;
    }
    return static_image_frame_;
  }

  target_us = clamp_non_negative(target_us);
  if (duration_us_ > 0 && target_us >= duration_us_) {
    target_us = std::max<int64_t>(0, duration_us_ - 1000);
  }

  int32_t expected_w = out_width_;
  int32_t expected_h = out_height_;
  compute_scaled_size(out_width_, out_height_, max_width, max_height,
                      &expected_w, &expected_h);
  auto matches_size = [expected_w, expected_h](
                          const std::shared_ptr<const BgraFrame>& f) -> bool {
    if (!f) return false;
    if (expected_w <= 0 || expected_h <= 0) return true;
    return f->width == expected_w && f->height == expected_h;
  };

  // Scale tolerance to actual frame duration so 60fps (16.67ms) never
  // aliases adjacent frames.
  const int64_t half_frame_us = std::min<int64_t>(
      (frame_duration_us_ * 3) / 5,
      std::max<int64_t>(2000, (frame_duration_us_ / 2) + 500));
  const bool is_forward_step =
      (last_req_target_us_ >= 0 && target_us >= last_req_target_us_ &&
       (target_us - last_req_target_us_) <=
           std::max<int64_t>(250000, frame_duration_us_ * 4));

  if (matches_size(last_returned_frame_) &&
      std::abs(last_returned_frame_->pts_us - target_us) <= half_frame_us) {
    if (!is_forward_step ||
        target_us <= last_returned_frame_->pts_us + half_frame_us) {
      last_req_target_us_ = target_us;
      return last_returned_frame_;
    }
  }

  if (cache) {
    if (auto cached = cache->find_nearest(path_, target_us, half_frame_us,
                                          expected_w, expected_h)) {
      if (is_forward_step && matches_size(last_returned_frame_) &&
          cached->pts_us < last_returned_frame_->pts_us &&
          std::abs(last_returned_frame_->pts_us - target_us) <=
              frame_duration_us_ + 4000) {
        last_req_target_us_ = target_us;
        return last_returned_frame_;
      }
      last_req_target_us_ = target_us;
      last_returned_frame_ = cached;
      fallback_frame_ = cached;
      return cached;
    }
    if (fast_scrub) {
      const int64_t fast_cache_tol_us =
          std::max<int64_t>(80000, frame_duration_us_ * 4);
      if (auto near_cached = cache->find_nearest(
              path_, target_us, fast_cache_tol_us, expected_w, expected_h)) {
        const bool is_same_as_shown =
            matches_size(last_returned_frame_) &&
            std::abs(near_cached->pts_us - last_returned_frame_->pts_us) <=
                half_frame_us;
        if (!is_same_as_shown) {
          if (options.out_is_exact) {
            *options.out_is_exact =
                std::abs(near_cached->pts_us - target_us) <= half_frame_us;
          }
          last_req_target_us_ = target_us;
          last_returned_frame_ = near_cached;
          fallback_frame_ = near_cached;
          return near_cached;
        }
      }
    }
  }

  if (decoder_draining_ && matches_size(last_frame_) &&
      last_decoded_pts_us_ >= 0 && target_us >= last_decoded_pts_us_) {
    last_req_target_us_ = target_us;
    last_returned_frame_ = last_frame_;
    return last_frame_;
  }

  AVStream* vs = fmt_ctx_->streams[video_stream_idx_];
  const int64_t forward_window_us = 1500000;  // 1.5s sequential decode window
  const bool size_mismatch_at_current =
      last_decoded_pts_us_ >= 0 &&
      last_decoded_pts_us_ >= target_us - half_frame_us &&
      !matches_size(last_frame_);
  const bool need_seek =
      last_decoded_pts_us_ < 0 || decoder_draining_ ||
      size_mismatch_at_current ||
      target_us < last_decoded_pts_us_ - half_frame_us ||
      (target_us - last_decoded_pts_us_) > forward_window_us;

  if (!need_seek && matches_size(last_frame_) && last_decoded_pts_us_ >= 0 &&
      last_decoded_pts_us_ >= target_us - half_frame_us) {
    last_req_target_us_ = target_us;
    last_returned_frame_ = last_frame_;
    return last_frame_;
  }

  bool aborted = false;
  bool pass_is_exact = true;

  auto run_decode_pass = [&](int64_t seek_target_us,
                             bool do_seek) -> std::shared_ptr<const BgraFrame> {
    if (hw_device_ctx_ && is_shared_hw_device_lost()) {
      if (!fallback_to_software(seek_target_us)) {
        return nullptr;
      }
      vs = fmt_ctx_->streams[video_stream_idx_];
      do_seek = false;
    }
    if (do_seek) {
      if (last_frame_) fallback_frame_ = last_frame_;
      int64_t seek_ts =
          us_to_pts(std::max<int64_t>(0, seek_target_us), vs->time_base);
      av_seek_frame(fmt_ctx_, video_stream_idx_, seek_ts, AVSEEK_FLAG_BACKWARD);
      avcodec_flush_buffers(codec_ctx_);
      decoder_draining_ = false;
      last_decoded_pts_us_ = -1;
      last_frame_.reset();
    }

    av_frame_unref(best_raw_frame_);
    int64_t best_raw_pts_us = -1;
    std::shared_ptr<const BgraFrame> converted_frame;
    bool reached_eof = false;
    int decoded_in_pass = 0;
    const auto pass_t0 = std::chrono::steady_clock::now();

    while (true) {
      if (options.should_abort && options.should_abort()) {
        aborted = true;
        av_frame_unref(best_raw_frame_);
        return nullptr;
      }

      int recv = avcodec_receive_frame(codec_ctx_, dec_frame_);
      if (recv == 0) {
        ++decoded_in_pass;
        int64_t raw_pts = dec_frame_->best_effort_timestamp;
        if (raw_pts == AV_NOPTS_VALUE) raw_pts = dec_frame_->pts;
        int64_t frame_us = (raw_pts != AV_NOPTS_VALUE)
                               ? pts_to_us(raw_pts, vs->time_base)
                               : std::max<int64_t>(0, target_us);
        last_decoded_pts_us_ = frame_us;

        if (frame_us >= target_us - half_frame_us) {
          av_frame_unref(best_raw_frame_);
          bool hw_xfer_failed = false;
          auto bgra = convert_avframe_to_bgra(dec_frame_, frame_us, max_width,
                                              max_height, &hw_xfer_failed);
          av_frame_unref(dec_frame_);
          if (hw_xfer_failed && hw_device_ctx_) {
            if (fallback_to_software(seek_target_us)) {
              vs = fmt_ctx_->streams[video_stream_idx_];
              reached_eof = false;
              decoded_in_pass = 0;
              continue;
            }
            break;
          }
          if (bgra) {
            converted_frame = bgra;
            last_frame_ = bgra;
            fallback_frame_ = bgra;
            if (cache) {
              cache->put(path_, frame_us / 1000, bgra);
            }
          }
          pass_is_exact = true;
          break;
        }

        // Fast-scrub progressive return: during rapid dragging across a long
        // GOP, surface either a fresh keyframe or the furthest decoded frame
        // after a 25ms decode slice so preview updates smoothly instead of
        // freezing, while keeping decoder state warm for the next pass.
        if (fast_scrub) {
          const int64_t elapsed_us =
              std::chrono::duration_cast<std::chrono::microseconds>(
                  std::chrono::steady_clock::now() - pass_t0)
                  .count();
          const bool far_after_keyframe =
              do_seek && decoded_in_pass == 1 &&
              (target_us - frame_us) > 250000 &&
              (!matches_size(last_returned_frame_) ||
               std::abs(last_returned_frame_->pts_us - frame_us) >
                   half_frame_us);
          const bool time_slice_done =
              elapsed_us >= 25000 &&
              (!matches_size(last_returned_frame_) ||
               std::abs(last_returned_frame_->pts_us - frame_us) >
                   half_frame_us);
          if (far_after_keyframe || time_slice_done) {
            av_frame_unref(best_raw_frame_);
            bool hw_xfer_failed = false;
            auto bgra = convert_avframe_to_bgra(dec_frame_, frame_us, max_width,
                                                max_height, &hw_xfer_failed);
            av_frame_unref(dec_frame_);
            if (hw_xfer_failed && hw_device_ctx_) {
              if (fallback_to_software(seek_target_us)) {
                vs = fmt_ctx_->streams[video_stream_idx_];
                reached_eof = false;
                decoded_in_pass = 0;
                continue;
              }
              break;
            }
            if (bgra) {
              converted_frame = bgra;
              last_frame_ = bgra;
              fallback_frame_ = bgra;
              if (cache) {
                cache->put(path_, frame_us / 1000, bgra);
              }
            }
            pass_is_exact = false;
            break;
          }
        }

        // Do not transfer/sws_scale intermediate skipped frames; retain the
        // latest raw frame only in case EOF arrives before target_us.
        av_frame_unref(best_raw_frame_);
        av_frame_move_ref(best_raw_frame_, dec_frame_);
        best_raw_pts_us = frame_us;
        continue;
      }
      if (recv == AVERROR_EOF) {
        decoder_draining_ = true;
        break;
      }
      if (recv != AVERROR(EAGAIN) && hw_device_ctx_) {
        av_frame_unref(best_raw_frame_);
        if (fallback_to_software(seek_target_us)) {
          vs = fmt_ctx_->streams[video_stream_idx_];
          reached_eof = false;
          decoded_in_pass = 0;
          continue;
        }
        break;
      }
      if (reached_eof) {
        break;
      }

      int rd = av_read_frame(fmt_ctx_, pkt_);
      if (rd < 0) {
        reached_eof = true;
        decoder_draining_ = true;
        avcodec_send_packet(codec_ctx_, nullptr);
        continue;
      }
      if (pkt_->stream_index == video_stream_idx_) {
        int send_err = avcodec_send_packet(codec_ctx_, pkt_);
        if (send_err < 0 && hw_device_ctx_) {
          // Fallback seamlessly to software decoder if HW decode errors mid-stream
          av_packet_unref(pkt_);
          av_frame_unref(best_raw_frame_);
          if (fallback_to_software(seek_target_us)) {
            vs = fmt_ctx_->streams[video_stream_idx_];
            reached_eof = false;
            decoded_in_pass = 0;
            continue;
          }
          break;
        }
      }
      av_packet_unref(pkt_);
    }

    if (!converted_frame && !aborted && best_raw_frame_->width > 0 &&
        best_raw_frame_->height > 0) {
      bool hw_xfer_failed = false;
      auto bgra = convert_avframe_to_bgra(best_raw_frame_, best_raw_pts_us,
                                          max_width, max_height,
                                          &hw_xfer_failed);
      if (hw_xfer_failed && hw_device_ctx_) {
        av_frame_unref(best_raw_frame_);
        if (fallback_to_software(seek_target_us)) {
          vs = fmt_ctx_->streams[video_stream_idx_];
          return nullptr;
        }
      }
      if (bgra) {
        converted_frame = bgra;
        last_frame_ = bgra;
        fallback_frame_ = bgra;
        if (cache) {
          cache->put(path_, best_raw_pts_us / 1000, bgra);
        }
      }
    }
    av_frame_unref(best_raw_frame_);
    return converted_frame;
  };

  auto decoded = run_decode_pass(target_us, need_seek);
  if (aborted) {
    if (options.out_aborted) *options.out_aborted = true;
    return nullptr;
  }
  if (!decoded && target_us > 0) {
    decoded = run_decode_pass(std::max<int64_t>(0, target_us - 1000000), true);
    if (aborted) {
      if (options.out_aborted) *options.out_aborted = true;
      return nullptr;
    }
    if (!decoded && target_us > 1000000) {
      decoded = run_decode_pass(0, true);
      if (aborted) {
        if (options.out_aborted) *options.out_aborted = true;
        return nullptr;
      }
    }
  }

  if (options.out_is_exact) {
    *options.out_is_exact = pass_is_exact;
  }

  if (decoded) {
    if (is_forward_step && pass_is_exact &&
        matches_size(last_returned_frame_) &&
        decoded->pts_us < last_returned_frame_->pts_us &&
        std::abs(last_returned_frame_->pts_us - target_us) <=
            frame_duration_us_ + 4000) {
      decoded = last_returned_frame_;
    }
    last_req_target_us_ = target_us;
    last_returned_frame_ = decoded;
    return decoded;
  }

  return last_returned_frame_ ? last_returned_frame_ : fallback_frame_;
}

// ======================= AudioSourceDecoder =======================

AudioSourceDecoder::AudioSourceDecoder(std::string path)
    : path_(std::move(path)) {
  open_internal();
}

AudioSourceDecoder::~AudioSourceDecoder() {
  std::lock_guard<std::mutex> lock(mu_);
  close_internal();
}

void AudioSourceDecoder::close_internal() {
  if (swr_ctx_) swr_free(&swr_ctx_);
  if (pkt_) av_packet_free(&pkt_);
  if (frame_) av_frame_free(&frame_);
  if (codec_ctx_) avcodec_free_context(&codec_ctx_);
  if (fmt_ctx_) avformat_close_input(&fmt_ctx_);
  opened_ = false;
}

bool AudioSourceDecoder::open_internal() {
  if (avformat_open_input(&fmt_ctx_, path_.c_str(), nullptr, nullptr) < 0) {
    return false;
  }
  if (avformat_find_stream_info(fmt_ctx_, nullptr) < 0) {
    return false;
  }
  const AVCodec* dec = nullptr;
  audio_stream_idx_ =
      av_find_best_stream(fmt_ctx_, AVMEDIA_TYPE_AUDIO, -1, -1, &dec, 0);
  if (audio_stream_idx_ < 0 || !dec) {
    return false;
  }
  AVStream* as = fmt_ctx_->streams[audio_stream_idx_];
  if (fmt_ctx_->duration != AV_NOPTS_VALUE && fmt_ctx_->duration > 0) {
    duration_us_ = av_rescale_q(fmt_ctx_->duration, AV_TIME_BASE_Q,
                                AVRational{1, 1000000});
  } else if (as->duration != AV_NOPTS_VALUE && as->duration > 0) {
    duration_us_ = pts_to_us(as->duration, as->time_base);
  }

  codec_ctx_ = avcodec_alloc_context3(dec);
  if (!codec_ctx_) return false;
  if (avcodec_parameters_to_context(codec_ctx_, as->codecpar) < 0) return false;
  if (avcodec_open2(codec_ctx_, dec, nullptr) < 0) return false;

  AVChannelLayout out_layout;
  av_channel_layout_default(&out_layout, 2);
  AVChannelLayout in_layout = codec_ctx_->ch_layout;
  if (in_layout.nb_channels <= 0) {
    av_channel_layout_default(&in_layout, 2);
  }

  if (swr_alloc_set_opts2(&swr_ctx_, &out_layout, AV_SAMPLE_FMT_FLT, 48000,
                          &in_layout, codec_ctx_->sample_fmt,
                          codec_ctx_->sample_rate, 0, nullptr) < 0 ||
      !swr_ctx_) {
    return false;
  }
  if (swr_init(swr_ctx_) < 0) return false;

  frame_ = av_frame_alloc();
  pkt_ = av_packet_alloc();
  if (!frame_ || !pkt_) return false;

  opened_ = true;
  return true;
}

void AudioSourceDecoder::seek_and_reset(int64_t target_us) {
  target_us = clamp_non_negative(target_us);
  AVStream* as = fmt_ctx_->streams[audio_stream_idx_];
  // Seek slightly before target to handle codec pre-roll
  int64_t seek_us = std::max<int64_t>(0, target_us - 50000);
  int64_t seek_ts = us_to_pts(seek_us, as->time_base);
  av_seek_frame(fmt_ctx_, audio_stream_idx_, seek_ts, AVSEEK_FLAG_BACKWARD);
  avcodec_flush_buffers(codec_ctx_);
  // Drain swresample internal delay
  swr_init(swr_ctx_);
  pcm_buffer_.clear();
  buffer_start_sample_ = -1;
  eof_reached_ = false;
}

bool AudioSourceDecoder::decode_more_until_us(int64_t target_end_us,
                                              int64_t req_start_sample) {
  const int64_t target_end_sample = (target_end_us * 48000LL) / 1000000LL + 2048;
  AVStream* as = fmt_ctx_->streams[audio_stream_idx_];

  while (!eof_reached_) {
    int64_t cur_end_sample =
        (buffer_start_sample_ >= 0)
            ? buffer_start_sample_ + static_cast<int64_t>(pcm_buffer_.size() / 2)
            : -1;
    if (cur_end_sample >= target_end_sample) {
      return true;
    }

    int recv = avcodec_receive_frame(codec_ctx_, frame_);
    if (recv == 0) {
      int64_t raw_pts = frame_->best_effort_timestamp != AV_NOPTS_VALUE
                            ? frame_->best_effort_timestamp
                            : frame_->pts;
      int64_t pts_us =
          (raw_pts != AV_NOPTS_VALUE) ? pts_to_us(raw_pts, as->time_base) : 0;
      int64_t frame_start_sample =
          av_rescale_q(pts_us, AVRational{1, 1000000}, AVRational{1, 48000});

      const int out_max_samples =
          swr_get_out_samples(swr_ctx_, frame_->nb_samples) + 32;
      std::vector<float> tmp(static_cast<size_t>(out_max_samples) * 2);
      uint8_t* out_planes[1] = {reinterpret_cast<uint8_t*>(tmp.data())};
      int converted = swr_convert(
          swr_ctx_, out_planes, out_max_samples,
          const_cast<const uint8_t**>(frame_->extended_data),
          frame_->nb_samples);
      if (converted > 0) {
        if (buffer_start_sample_ < 0) {
          if (frame_start_sample > req_start_sample &&
              frame_start_sample - req_start_sample <= 4800) {
            const int64_t pad = frame_start_sample - req_start_sample;
            buffer_start_sample_ = req_start_sample;
            pcm_buffer_.assign(static_cast<size_t>(pad) * 2, 0.0f);
          } else {
            buffer_start_sample_ = frame_start_sample;
          }
        }
        size_t old_size = pcm_buffer_.size();
        pcm_buffer_.resize(old_size + static_cast<size_t>(converted) * 2);
        std::memcpy(pcm_buffer_.data() + old_size, tmp.data(),
                    static_cast<size_t>(converted) * 2 * sizeof(float));
      }
      continue;
    }
    if (recv == AVERROR_EOF) {
      eof_reached_ = true;
      break;
    }

    int rd = av_read_frame(fmt_ctx_, pkt_);
    if (rd < 0) {
      avcodec_send_packet(codec_ctx_, nullptr);
      continue;
    }
    if (pkt_->stream_index == audio_stream_idx_) {
      avcodec_send_packet(codec_ctx_, pkt_);
    }
    av_packet_unref(pkt_);
  }

  return !pcm_buffer_.empty();
}

bool AudioSourceDecoder::read_stereo_f32(int64_t start_us,
                                         int32_t sample_count,
                                         double speed,
                                         float* out_interleaved) {
  std::lock_guard<std::mutex> lock(mu_);
  if (!opened_ || sample_count <= 0 || !out_interleaved) return false;
  std::fill(out_interleaved, out_interleaved + sample_count * 2, 0.0f);

  speed = std::clamp(speed, 0.1, 16.0);
  const int64_t src_span_us = static_cast<int64_t>(
      std::ceil((static_cast<double>(sample_count) / 48000.0) * speed * 1000000.0)) +
      20000;
  const int64_t req_start_sample =
      av_rescale_q(clamp_non_negative(start_us), AVRational{1, 1000000},
                   AVRational{1, 48000});

  const int64_t buf_frames = static_cast<int64_t>(pcm_buffer_.size() / 2);
  if (buffer_start_sample_ < 0 || req_start_sample < buffer_start_sample_ ||
      req_start_sample > buffer_start_sample_ + buf_frames + 48000) {
    seek_and_reset(start_us);
  }

  decode_more_until_us(start_us + src_span_us, req_start_sample);
  if (buffer_start_sample_ < 0 || pcm_buffer_.empty()) {
    return false;
  }

  const int64_t avail_frames = static_cast<int64_t>(pcm_buffer_.size() / 2);
  for (int32_t i = 0; i < sample_count; ++i) {
    double pos_f = static_cast<double>(req_start_sample) +
                   static_cast<double>(i) * speed;
    int64_t idx0 = static_cast<int64_t>(std::floor(pos_f)) - buffer_start_sample_;
    double frac = pos_f - std::floor(pos_f);
    if (idx0 >= 0 && idx0 + 1 < avail_frames) {
      float l0 = pcm_buffer_[static_cast<size_t>(idx0) * 2];
      float r0 = pcm_buffer_[static_cast<size_t>(idx0) * 2 + 1];
      float l1 = pcm_buffer_[static_cast<size_t>(idx0 + 1) * 2];
      float r1 = pcm_buffer_[static_cast<size_t>(idx0 + 1) * 2 + 1];
      out_interleaved[i * 2] = static_cast<float>(l0 + (l1 - l0) * frac);
      out_interleaved[i * 2 + 1] = static_cast<float>(r0 + (r1 - r0) * frac);
    } else if (idx0 >= 0 && idx0 < avail_frames) {
      out_interleaved[i * 2] = pcm_buffer_[static_cast<size_t>(idx0) * 2];
      out_interleaved[i * 2 + 1] = pcm_buffer_[static_cast<size_t>(idx0) * 2 + 1];
    }
  }

  // Keep up to 1 second behind current read position to avoid runaway memory growth
  const int64_t keep_from = std::max<int64_t>(buffer_start_sample_, req_start_sample - 48000);
  const int64_t trim_frames = keep_from - buffer_start_sample_;
  if (trim_frames > 48000 && trim_frames < avail_frames) {
    pcm_buffer_.erase(pcm_buffer_.begin(),
                      pcm_buffer_.begin() + trim_frames * 2);
    buffer_start_sample_ += trim_frames;
  }

  return true;
}

// ======================= MediaDecoderPool =======================

namespace {

bool clip_in_list(const std::vector<std::string>* list,
                  const std::string& id) {
  if (!list || id.empty()) return false;
  return std::find(list->begin(), list->end(), id) != list->end();
}

}  // namespace

void MediaDecoderPool::set_limits(size_t max_video_decoders,
                                  size_t max_audio_decoders,
                                  std::chrono::milliseconds idle_timeout) {
  {
    std::lock_guard<std::mutex> lock(video_mu_);
    max_video_decoders_ = std::max<size_t>(1, max_video_decoders);
    idle_timeout_ = idle_timeout;
    evict_video_locked(std::chrono::steady_clock::now(), "", nullptr, false);
  }
  {
    std::lock_guard<std::mutex> lock(audio_mu_);
    max_audio_decoders_ = std::max<size_t>(1, max_audio_decoders);
    idle_timeout_ = idle_timeout;
    evict_audio_locked(std::chrono::steady_clock::now(), "", nullptr, false);
  }
}

void MediaDecoderPool::evict_video_locked(
    std::chrono::steady_clock::time_point now,
    const std::string& protected_clip_id,
    const std::vector<std::string>* active_frame_clip_ids,
    bool keep_most_recent) {
  uint64_t most_recent_seq = 0;
  if (keep_most_recent) {
    for (const auto& kv : video_slots_) {
      for (const auto& s : kv.second) {
        if (!s.clip_id.empty() && s.last_used > most_recent_seq) {
          most_recent_seq = s.last_used;
        }
      }
    }
  }

  auto is_protected = [&](const VideoSlot& s) {
    if (s.decoder && s.decoder.use_count() > 1) return true;
    if (!protected_clip_id.empty() && s.clip_id == protected_clip_id) {
      return true;
    }
    if (clip_in_list(active_frame_clip_ids, s.clip_id)) return true;
    return false;
  };

  // 1. Evict idle decoders past idle_timeout_.
  if (idle_timeout_.count() > 0) {
    for (auto it = video_slots_.begin(); it != video_slots_.end();) {
      auto& vec = it->second;
      vec.erase(
          std::remove_if(vec.begin(), vec.end(),
                         [&](const VideoSlot& s) {
                           if (is_protected(s)) return false;
                           if (keep_most_recent && most_recent_seq > 0 &&
                               s.last_used == most_recent_seq) {
                             return false;
                           }
                           return (now - s.last_used_time) >= idle_timeout_;
                         }),
          vec.end());
      if (vec.empty()) {
        it = video_slots_.erase(it);
      } else {
        ++it;
      }
    }
  }

  // 2. Enforce global count limit via strict LRU.
  size_t total = 0;
  for (const auto& kv : video_slots_) total += kv.second.size();
  while (total > max_video_decoders_) {
    auto best_map_it = video_slots_.end();
    size_t best_idx = 0;
    uint64_t oldest_seq = UINT64_MAX;
    for (auto it = video_slots_.begin(); it != video_slots_.end(); ++it) {
      for (size_t i = 0; i < it->second.size(); ++i) {
        const auto& s = it->second[i];
        if (is_protected(s)) continue;
        if (s.last_used < oldest_seq) {
          oldest_seq = s.last_used;
          best_map_it = it;
          best_idx = i;
        }
      }
    }
    if (best_map_it == video_slots_.end()) break;
    best_map_it->second.erase(best_map_it->second.begin() +
                              static_cast<ptrdiff_t>(best_idx));
    if (best_map_it->second.empty()) {
      video_slots_.erase(best_map_it);
    }
    --total;
  }
}

void MediaDecoderPool::evict_audio_locked(
    std::chrono::steady_clock::time_point now,
    const std::string& protected_clip_id,
    const std::vector<std::string>* active_block_clip_ids,
    bool keep_most_recent) {
  uint64_t most_recent_seq = 0;
  if (keep_most_recent) {
    for (const auto& kv : audio_slots_) {
      for (const auto& s : kv.second) {
        if (!s.clip_id.empty() && s.last_used > most_recent_seq) {
          most_recent_seq = s.last_used;
        }
      }
    }
  }

  auto is_protected = [&](const AudioSlot& s) {
    if (s.decoder && s.decoder.use_count() > 1) return true;
    if (!protected_clip_id.empty() && s.clip_id == protected_clip_id) {
      return true;
    }
    if (clip_in_list(active_block_clip_ids, s.clip_id)) return true;
    return false;
  };

  if (idle_timeout_.count() > 0) {
    for (auto it = audio_slots_.begin(); it != audio_slots_.end();) {
      auto& vec = it->second;
      vec.erase(
          std::remove_if(vec.begin(), vec.end(),
                         [&](const AudioSlot& s) {
                           if (is_protected(s)) return false;
                           if (keep_most_recent && most_recent_seq > 0 &&
                               s.last_used == most_recent_seq) {
                             return false;
                           }
                           return (now - s.last_used_time) >= idle_timeout_;
                         }),
          vec.end());
      if (vec.empty()) {
        it = audio_slots_.erase(it);
      } else {
        ++it;
      }
    }
  }

  size_t total = 0;
  for (const auto& kv : audio_slots_) total += kv.second.size();
  while (total > max_audio_decoders_) {
    auto best_map_it = audio_slots_.end();
    size_t best_idx = 0;
    uint64_t oldest_seq = UINT64_MAX;
    for (auto it = audio_slots_.begin(); it != audio_slots_.end(); ++it) {
      for (size_t i = 0; i < it->second.size(); ++i) {
        const auto& s = it->second[i];
        if (is_protected(s)) continue;
        if (s.last_used < oldest_seq) {
          oldest_seq = s.last_used;
          best_map_it = it;
          best_idx = i;
        }
      }
    }
    if (best_map_it == audio_slots_.end()) break;
    best_map_it->second.erase(best_map_it->second.begin() +
                              static_cast<ptrdiff_t>(best_idx));
    if (best_map_it->second.empty()) {
      audio_slots_.erase(best_map_it);
    }
    --total;
  }
}

std::shared_ptr<VideoSourceDecoder> MediaDecoderPool::get_video(
    const std::string& path,
    bool is_image,
    const std::string& clip_id,
    const std::vector<std::string>* active_frame_clip_ids) {
  if (path.empty()) return nullptr;
  const auto now = std::chrono::steady_clock::now();
  {
    std::lock_guard<std::mutex> lock(video_mu_);
    auto it = video_slots_.find(path);
    if (it != video_slots_.end()) {
      auto& slots = it->second;
      if (clip_id.empty()) {
        if (!slots.empty()) {
          slots.front().last_used = ++use_counter_;
          slots.front().last_used_time = now;
          return slots.front().decoder;
        }
      } else {
        for (auto& s : slots) {
          if (s.clip_id == clip_id) {
            s.last_used = ++use_counter_;
            s.last_used_time = now;
            return s.decoder;
          }
        }
        for (auto& s : slots) {
          if (s.clip_id.empty()) {
            s.clip_id = clip_id;
            s.last_used = ++use_counter_;
            s.last_used_time = now;
            return s.decoder;
          }
        }
        // Reuse an idle slot of the same file for non-overlapping sequential
        // clips so 200 sequential cuts of one file keep a single decoder warm
        // instead of allocating kMaxDecodersPerPath duplicate decoders.
        if (active_frame_clip_ids != nullptr && !slots.empty()) {
          VideoSlot* reusable = nullptr;
          for (auto& s : slots) {
            if (s.decoder && s.decoder.use_count() == 1 &&
                !clip_in_list(active_frame_clip_ids, s.clip_id)) {
              if (!reusable || s.last_used < reusable->last_used) {
                reusable = &s;
              }
            }
          }
          if (reusable) {
            reusable->clip_id = clip_id;
            reusable->last_used = ++use_counter_;
            reusable->last_used_time = now;
            return reusable->decoder;
          }
        }
        if (slots.size() >= kMaxDecodersPerPath) {
          auto oldest = std::min_element(
              slots.begin(), slots.end(),
              [](const VideoSlot& a, const VideoSlot& b) {
                return a.last_used < b.last_used;
              });
          oldest->clip_id = clip_id;
          oldest->last_used = ++use_counter_;
          oldest->last_used_time = now;
          return oldest->decoder;
        }
      }
    }
  }

  auto dec =
      std::make_shared<VideoSourceDecoder>(path, is_image, enable_hw_accel_);
  if (!dec->is_open()) return nullptr;

  std::lock_guard<std::mutex> lock(video_mu_);
  auto& slots = video_slots_[path];
  if (!clip_id.empty()) {
    for (auto& s : slots) {
      if (s.clip_id == clip_id) {
        s.last_used = ++use_counter_;
        s.last_used_time = now;
        return s.decoder;
      }
    }
    for (auto& s : slots) {
      if (s.clip_id.empty()) {
        s.clip_id = clip_id;
        s.last_used = ++use_counter_;
        s.last_used_time = now;
        return s.decoder;
      }
    }
  }
  slots.push_back(VideoSlot{clip_id, dec, ++use_counter_, now});
  evict_video_locked(now, clip_id, active_frame_clip_ids, false);
  return dec;
}

std::shared_ptr<AudioSourceDecoder> MediaDecoderPool::get_audio(
    const std::string& path,
    const std::string& clip_id,
    const std::vector<std::string>* active_block_clip_ids) {
  if (path.empty()) return nullptr;
  const auto now = std::chrono::steady_clock::now();
  {
    std::lock_guard<std::mutex> lock(audio_mu_);
    auto it = audio_slots_.find(path);
    if (it != audio_slots_.end()) {
      auto& slots = it->second;
      if (clip_id.empty()) {
        if (!slots.empty()) {
          slots.front().last_used = ++use_counter_;
          slots.front().last_used_time = now;
          return slots.front().decoder;
        }
      } else {
        for (auto& s : slots) {
          if (s.clip_id == clip_id) {
            s.last_used = ++use_counter_;
            s.last_used_time = now;
            return s.decoder;
          }
        }
        for (auto& s : slots) {
          if (s.clip_id.empty()) {
            s.clip_id = clip_id;
            s.last_used = ++use_counter_;
            s.last_used_time = now;
            return s.decoder;
          }
        }
        if (active_block_clip_ids != nullptr && !slots.empty()) {
          AudioSlot* reusable = nullptr;
          for (auto& s : slots) {
            if (s.decoder && s.decoder.use_count() == 1 &&
                !clip_in_list(active_block_clip_ids, s.clip_id)) {
              if (!reusable || s.last_used < reusable->last_used) {
                reusable = &s;
              }
            }
          }
          if (reusable) {
            reusable->clip_id = clip_id;
            reusable->last_used = ++use_counter_;
            reusable->last_used_time = now;
            return reusable->decoder;
          }
        }
        if (slots.size() >= kMaxDecodersPerPath) {
          auto oldest = std::min_element(
              slots.begin(), slots.end(),
              [](const AudioSlot& a, const AudioSlot& b) {
                return a.last_used < b.last_used;
              });
          oldest->clip_id = clip_id;
          oldest->last_used = ++use_counter_;
          oldest->last_used_time = now;
          return oldest->decoder;
        }
      }
    }
  }

  auto dec = std::make_shared<AudioSourceDecoder>(path);
  if (!dec->is_open()) return nullptr;

  std::lock_guard<std::mutex> lock(audio_mu_);
  auto& slots = audio_slots_[path];
  if (!clip_id.empty()) {
    for (auto& s : slots) {
      if (s.clip_id == clip_id) {
        s.last_used = ++use_counter_;
        s.last_used_time = now;
        return s.decoder;
      }
    }
    for (auto& s : slots) {
      if (s.clip_id.empty()) {
        s.clip_id = clip_id;
        s.last_used = ++use_counter_;
        s.last_used_time = now;
        return s.decoder;
      }
    }
  }
  slots.push_back(AudioSlot{clip_id, dec, ++use_counter_, now});
  evict_audio_locked(now, clip_id, active_block_clip_ids, false);
  return dec;
}

void MediaDecoderPool::sync_active_clips(
    const std::vector<std::string>& active_clip_ids) {
  auto is_active = [&](const std::string& id) {
    if (id.empty()) return false;
    return std::find(active_clip_ids.begin(), active_clip_ids.end(), id) !=
           active_clip_ids.end();
  };
  const auto now = std::chrono::steady_clock::now();
  {
    std::lock_guard<std::mutex> lock(video_mu_);
    for (auto& kv : video_slots_) {
      for (auto& s : kv.second) {
        if (!s.clip_id.empty() && !is_active(s.clip_id)) {
          s.clip_id.clear();
        }
      }
    }
    evict_video_locked(now, "", nullptr, true);
  }
  {
    std::lock_guard<std::mutex> lock(audio_mu_);
    for (auto& kv : audio_slots_) {
      for (auto& s : kv.second) {
        if (!s.clip_id.empty() && !is_active(s.clip_id)) {
          s.clip_id.clear();
        }
      }
    }
    evict_audio_locked(now, "", nullptr, true);
  }
}

void MediaDecoderPool::sync_active_media(
    const std::vector<std::string>& active_clip_ids,
    const std::unordered_set<std::string>& active_paths) {
  auto is_active = [&](const std::string& id) {
    if (id.empty()) return false;
    return std::find(active_clip_ids.begin(), active_clip_ids.end(), id) !=
           active_clip_ids.end();
  };
  const auto now = std::chrono::steady_clock::now();
  {
    std::lock_guard<std::mutex> lock(video_mu_);
    for (auto it = video_slots_.begin(); it != video_slots_.end();) {
      const bool path_active = active_paths.find(it->first) != active_paths.end();
      if (!path_active) {
        auto& vec = it->second;
        vec.erase(std::remove_if(vec.begin(), vec.end(),
                                 [](const VideoSlot& s) {
                                   return !s.decoder ||
                                          s.decoder.use_count() == 1;
                                 }),
                  vec.end());
        if (vec.empty()) {
          it = video_slots_.erase(it);
          continue;
        }
      }
      for (auto& s : it->second) {
        if (!s.clip_id.empty() && !is_active(s.clip_id)) {
          s.clip_id.clear();
        }
      }
      ++it;
    }
    evict_video_locked(now, "", nullptr, true);
  }
  {
    std::lock_guard<std::mutex> lock(audio_mu_);
    for (auto it = audio_slots_.begin(); it != audio_slots_.end();) {
      const bool path_active = active_paths.find(it->first) != active_paths.end();
      if (!path_active) {
        auto& vec = it->second;
        vec.erase(std::remove_if(vec.begin(), vec.end(),
                                 [](const AudioSlot& s) {
                                   return !s.decoder ||
                                          s.decoder.use_count() == 1;
                                 }),
                  vec.end());
        if (vec.empty()) {
          it = audio_slots_.erase(it);
          continue;
        }
      }
      for (auto& s : it->second) {
        if (!s.clip_id.empty() && !is_active(s.clip_id)) {
          s.clip_id.clear();
        }
      }
      ++it;
    }
    evict_audio_locked(now, "", nullptr, true);
  }
}

void MediaDecoderPool::evict_idle(std::chrono::steady_clock::time_point now,
                                  bool keep_most_recent) {
  {
    std::lock_guard<std::mutex> lock(video_mu_);
    evict_video_locked(now, "", nullptr, keep_most_recent);
  }
  {
    std::lock_guard<std::mutex> lock(audio_mu_);
    evict_audio_locked(now, "", nullptr, keep_most_recent);
  }
}

size_t MediaDecoderPool::video_decoder_count() {
  std::lock_guard<std::mutex> lock(video_mu_);
  size_t total = 0;
  for (const auto& kv : video_slots_) total += kv.second.size();
  return total;
}

size_t MediaDecoderPool::audio_decoder_count() {
  std::lock_guard<std::mutex> lock(audio_mu_);
  size_t total = 0;
  for (const auto& kv : audio_slots_) total += kv.second.size();
  return total;
}

bool MediaDecoderPool::any_hw_active() {
  std::lock_guard<std::mutex> lock(video_mu_);
  for (const auto& kv : video_slots_) {
    for (const auto& s : kv.second) {
      if (s.decoder && s.decoder->hw_active()) return true;
    }
  }
  return false;
}

void MediaDecoderPool::clear() {
  {
    std::lock_guard<std::mutex> lock(video_mu_);
    video_slots_.clear();
  }
  {
    std::lock_guard<std::mutex> lock(audio_mu_);
    audio_slots_.clear();
  }
}

bool MediaDecoderPool::has_live_shared_hw_device() {
#if defined(_WIN32)
  return SharedD3D11VaDeviceManager::instance().has_live();
#else
  return false;
#endif
}

void MediaDecoderPool::invalidate_shared_hw_device_for_test() {
#if defined(_WIN32)
  SharedD3D11VaDeviceManager::instance().invalidate(nullptr);
#endif
}

void MediaDecoderPool::set_hw_device_unavailable_for_test(bool unavailable) {
#if defined(_WIN32)
  SharedD3D11VaDeviceManager::instance().set_force_unavailable(unavailable);
#else
  (void)unavailable;
#endif
}

}  // namespace vexumi
