#pragma once

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

#include "frame_cache.hpp"

struct AVBufferRef;
struct AVCodecContext;
struct AVFormatContext;
struct AVFrame;
struct AVPacket;
struct SwrContext;
struct SwsContext;

namespace vexumi {

struct SharedD3D11VaDevice;

struct VideoDecodeOptions {
  int32_t max_width = 0;
  int32_t max_height = 0;
  bool fast_scrub = false;
  std::function<bool()> should_abort = nullptr;
  bool* out_aborted = nullptr;
  bool* out_is_exact = nullptr;
};

class VideoSourceDecoder {
 public:
  VideoSourceDecoder(std::string path,
                     bool is_image,
                     bool enable_hw_accel,
                     int32_t max_sw_threads = 0);
  ~VideoSourceDecoder();

  VideoSourceDecoder(const VideoSourceDecoder&) = delete;
  VideoSourceDecoder& operator=(const VideoSourceDecoder&) = delete;

  bool is_open() const { return opened_; }
  bool hw_active() const { return hw_device_ctx_ != nullptr; }
  void* hw_device_ptr() const;
  bool is_hw_multithread_protected() const;
  int32_t width() const { return out_width_; }
  int32_t height() const { return out_height_; }
  int64_t duration_us() const { return duration_us_; }

  std::shared_ptr<const BgraFrame> decode_frame_at(int64_t target_us,
                                                   FrameCache* cache,
                                                   int32_t max_width = 0,
                                                   int32_t max_height = 0);

  std::shared_ptr<const BgraFrame> decode_frame_with_options(
      int64_t target_us,
      FrameCache* cache,
      const VideoDecodeOptions& options);

 private:
  bool open_internal(bool try_hw);
  void close_internal();
  bool is_shared_hw_device_lost() const;
  bool fallback_to_software(int64_t seek_target_us);
  std::shared_ptr<BgraFrame> convert_avframe_to_bgra(
      AVFrame* src_frame,
      int64_t pts_us,
      int32_t max_width,
      int32_t max_height,
      bool* out_hw_transfer_failed = nullptr);

  std::string path_;
  bool is_image_ = false;
  bool enable_hw_accel_ = true;
  int32_t max_sw_threads_ = 0;
  bool opened_ = false;
  std::mutex mu_;

  AVFormatContext* fmt_ctx_ = nullptr;
  AVCodecContext* codec_ctx_ = nullptr;
  AVBufferRef* hw_device_ctx_ = nullptr;
  std::shared_ptr<SharedD3D11VaDevice> shared_hw_device_;
  SwsContext* sws_ctx_ = nullptr;
  AVFrame* hw_xfer_frame_ = nullptr;
  AVFrame* dec_frame_ = nullptr;
  AVFrame* best_raw_frame_ = nullptr;
  AVPacket* pkt_ = nullptr;

  int video_stream_idx_ = -1;
  int32_t rotation_deg_ = 0;
  int32_t out_width_ = 0;
  int32_t out_height_ = 0;
  int64_t duration_us_ = 0;
  int64_t frame_duration_us_ = 33333;
  int64_t last_decoded_pts_us_ = -1;
  int64_t last_req_target_us_ = -1;
  bool decoder_draining_ = false;
  int32_t sws_src_w_ = 0;
  int32_t sws_src_h_ = 0;
  int32_t sws_dst_w_ = 0;
  int32_t sws_dst_h_ = 0;
  int sws_src_fmt_ = -1;
  std::vector<uint8_t> sws_temp_;

  std::shared_ptr<const BgraFrame> static_image_frame_;
  std::shared_ptr<const BgraFrame> last_frame_;
  std::shared_ptr<const BgraFrame> last_returned_frame_;
  // Last successfully decoded picture. Kept across seek/flush so a scrubbing
  // scrub never presents a black frame while the next picture is decoding.
  std::shared_ptr<const BgraFrame> fallback_frame_;
};

class AudioSourceDecoder {
 public:
  explicit AudioSourceDecoder(std::string path);
  ~AudioSourceDecoder();

  AudioSourceDecoder(const AudioSourceDecoder&) = delete;
  AudioSourceDecoder& operator=(const AudioSourceDecoder&) = delete;

  bool is_open() const { return opened_; }
  int64_t duration_us() const { return duration_us_; }

  // Fills interleaved 48kHz stereo float32 samples for [start_us, start_us + sample_count / 48000s)
  // Returns true if samples were produced (fills 0 beyond EOF).
  bool read_stereo_f32(int64_t start_us,
                       int32_t sample_count,
                       double speed,
                       float* out_interleaved);

 private:
  bool open_internal();
  void close_internal();
  bool decode_more_until_us(int64_t target_end_us, int64_t req_start_sample);
  void seek_and_reset(int64_t target_us);

  std::string path_;
  bool opened_ = false;
  std::mutex mu_;

  AVFormatContext* fmt_ctx_ = nullptr;
  AVCodecContext* codec_ctx_ = nullptr;
  SwrContext* swr_ctx_ = nullptr;
  AVFrame* frame_ = nullptr;
  AVPacket* pkt_ = nullptr;
  int audio_stream_idx_ = -1;
  int64_t duration_us_ = 0;
  bool eof_reached_ = false;

  // Ring/linear PCM buffer of decoded 48kHz stereo float32 starting at buffer_start_sample_
  int64_t buffer_start_sample_ = 0;
  std::vector<float> pcm_buffer_;  // 2 * num_frames
};

class MediaDecoderPool {
 public:
  static constexpr size_t kMaxDecodersPerPath = 4;
  static constexpr size_t kDefaultMaxVideoDecoders = 6;
  static constexpr size_t kDefaultMaxAudioDecoders = 8;
  static constexpr int64_t kDefaultIdleTimeoutMs = 30000;

  explicit MediaDecoderPool(
      bool enable_hw_accel = true,
      size_t max_video_decoders = kDefaultMaxVideoDecoders,
      size_t max_audio_decoders = kDefaultMaxAudioDecoders,
      std::chrono::milliseconds idle_timeout =
          std::chrono::milliseconds(kDefaultIdleTimeoutMs))
      : enable_hw_accel_(enable_hw_accel),
        max_video_decoders_(std::max<size_t>(1, max_video_decoders)),
        max_audio_decoders_(std::max<size_t>(1, max_audio_decoders)),
        idle_timeout_(idle_timeout) {}

  void set_limits(size_t max_video_decoders,
                  size_t max_audio_decoders,
                  std::chrono::milliseconds idle_timeout);

  std::shared_ptr<VideoSourceDecoder> get_video(
      const std::string& path,
      bool is_image,
      const std::string& clip_id = "",
      const std::vector<std::string>* active_frame_clip_ids = nullptr);
  std::shared_ptr<AudioSourceDecoder> get_audio(
      const std::string& path,
      const std::string& clip_id = "",
      const std::vector<std::string>* active_block_clip_ids = nullptr);
  void sync_active_clips(const std::vector<std::string>& active_clip_ids);
  void sync_active_media(const std::vector<std::string>& active_clip_ids,
                         const std::unordered_set<std::string>& active_paths);
  void evict_idle(
      std::chrono::steady_clock::time_point now =
          std::chrono::steady_clock::now(),
      bool keep_most_recent = false);
  size_t video_decoder_count();
  size_t audio_decoder_count();
  bool any_hw_active();
  void clear();

  // Process-wide shared D3D11VA device helpers (diagnostics & unit tests).
  static bool has_live_shared_hw_device();
  static void invalidate_shared_hw_device_for_test();
  static void set_hw_device_unavailable_for_test(bool unavailable);

 private:
  struct VideoSlot {
    std::string clip_id;
    std::shared_ptr<VideoSourceDecoder> decoder;
    uint64_t last_used = 0;
    std::chrono::steady_clock::time_point last_used_time{};
  };

  struct AudioSlot {
    std::string clip_id;
    std::shared_ptr<AudioSourceDecoder> decoder;
    uint64_t last_used = 0;
    std::chrono::steady_clock::time_point last_used_time{};
  };

  void evict_video_locked(
      std::chrono::steady_clock::time_point now,
      const std::string& protected_clip_id,
      const std::vector<std::string>* active_frame_clip_ids,
      bool keep_most_recent);
  void evict_audio_locked(
      std::chrono::steady_clock::time_point now,
      const std::string& protected_clip_id,
      const std::vector<std::string>* active_block_clip_ids,
      bool keep_most_recent);

  bool enable_hw_accel_;
  size_t max_video_decoders_;
  size_t max_audio_decoders_;
  std::chrono::milliseconds idle_timeout_;
  std::mutex video_mu_;
  std::mutex audio_mu_;
  std::atomic<uint64_t> use_counter_{0};
  std::unordered_map<std::string, std::vector<VideoSlot>> video_slots_;
  std::unordered_map<std::string, std::vector<AudioSlot>> audio_slots_;
};

}  // namespace vexumi
