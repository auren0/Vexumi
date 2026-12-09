#include "vexumi_engine.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include <nlohmann/json.hpp>

extern "C" {
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/avutil.h>
#include <libavutil/channel_layout.h>
#include <libavutil/opt.h>
#include <libswresample/swresample.h>
#include <libswscale/swscale.h>
}

#include "audio_mixer.hpp"
#include "compositor.hpp"
#include "frame_cache.hpp"
#include "media_decoder.hpp"
#include "rational_time.hpp"
#include "text_renderer.hpp"
#include "timeline_model.hpp"

struct VexExportJob {
  std::atomic<int32_t> state{0};  // 0=idle,1=running,2=done,3=cancelled,4=failed
  std::atomic<double> progress{0.0};
  std::atomic<int64_t> current_frame{0};
  std::atomic<int64_t> total_frames{0};
  std::atomic<int64_t> elapsed_ms{0};
  std::atomic<bool> cancel_requested{false};

  std::mutex info_mu;
  std::string selected_encoder;
  std::string error_message;

  vexumi::TimelineSnapshot snapshot;
  std::string output_path;
  int32_t width = 1920;
  int32_t height = 1080;
  int32_t fps_num = 30;
  int32_t fps_den = 1;
  int32_t video_bitrate_kbps = 8000;
  int32_t audio_bitrate_kbps = 192;
  std::string preferred_encoder = "auto";

  std::thread worker;

  ~VexExportJob() {
    cancel_requested.store(true);
    if (worker.joinable()) {
      worker.join();
    }
  }
};

namespace {

void set_error(VexExportJob* job, const std::string& msg) {
  std::lock_guard<std::mutex> lock(job->info_mu);
  job->error_message = msg;
}

AVPixelFormat choose_video_pix_fmt(const AVCodec* codec) {
  const enum AVPixelFormat* fmts = nullptr;
#if LIBAVCODEC_VERSION_MAJOR >= 61
  int count = 0;
  if (avcodec_get_supported_config(nullptr, codec, AV_CODEC_CONFIG_PIX_FORMAT,
                                   0, reinterpret_cast<const void**>(&fmts),
                                   &count) >= 0 &&
      fmts && count > 0) {
    for (int i = 0; i < count; ++i) {
      if (fmts[i] == AV_PIX_FMT_YUV420P) return AV_PIX_FMT_YUV420P;
    }
    for (int i = 0; i < count; ++i) {
      if (fmts[i] == AV_PIX_FMT_NV12) return AV_PIX_FMT_NV12;
    }
    return fmts[0];
  }
#endif
  (void)fmts;
  return AV_PIX_FMT_YUV420P;
}

AVSampleFormat choose_audio_sample_fmt(const AVCodec* codec) {
  const enum AVSampleFormat* fmts = nullptr;
#if LIBAVCODEC_VERSION_MAJOR >= 61
  int count = 0;
  if (avcodec_get_supported_config(nullptr, codec, AV_CODEC_CONFIG_SAMPLE_FORMAT,
                                   0, reinterpret_cast<const void**>(&fmts),
                                   &count) >= 0 &&
      fmts && count > 0) {
    for (int i = 0; i < count; ++i) {
      if (fmts[i] == AV_SAMPLE_FMT_FLTP) return AV_SAMPLE_FMT_FLTP;
    }
    for (int i = 0; i < count; ++i) {
      if (fmts[i] == AV_SAMPLE_FMT_S16) return AV_SAMPLE_FMT_S16;
    }
    return fmts[0];
  }
#endif
  (void)fmts;
  return AV_SAMPLE_FMT_FLTP;
}

bool try_open_video_encoder(const char* name,
                            int32_t width,
                            int32_t height,
                            int32_t fps_num,
                            int32_t fps_den,
                            int32_t bitrate_kbps,
                            bool global_header,
                            const AVCodec** out_codec,
                            AVCodecContext** out_ctx) {
  const AVCodec* codec = avcodec_find_encoder_by_name(name);
  if (!codec) return false;
  AVCodecContext* ctx = avcodec_alloc_context3(codec);
  if (!ctx) return false;

  ctx->width = width;
  ctx->height = height;
  ctx->time_base = AVRational{fps_den, fps_num};
  ctx->framerate = AVRational{fps_num, fps_den};
  ctx->pix_fmt = choose_video_pix_fmt(codec);
  ctx->bit_rate = static_cast<int64_t>(bitrate_kbps) * 1000LL;
  ctx->gop_size = std::max(1, fps_num / std::max(1, fps_den));
  ctx->max_b_frames = 0;
  if (global_header) {
    ctx->flags |= AV_CODEC_FLAG_GLOBAL_HEADER;
  }

  AVDictionary* opts = nullptr;
  if (std::strcmp(name, "h264_nvenc") == 0) {
    av_dict_set(&opts, "preset", "p4", 0);
  } else if (std::strcmp(name, "h264_mf") == 0) {
    av_dict_set(&opts, "rate_control", "cbr", 0);
  }

  int err = avcodec_open2(ctx, codec, &opts);
  av_dict_free(&opts);
  if (err < 0) {
    avcodec_free_context(&ctx);
    return false;
  }

  *out_codec = codec;
  *out_ctx = ctx;
  return true;
}

int write_encoder_packet(AVFormatContext* format, AVCodecContext* encoder,
                         AVStream* stream, AVPacket* packet) {
  // Some hardware encoders omit the duration, including on the final packet.
  if (encoder->codec_type == AVMEDIA_TYPE_VIDEO && packet->duration <= 0) {
    packet->duration = 1;
  }
  av_packet_rescale_ts(packet, encoder->time_base, stream->time_base);
  packet->stream_index = stream->index;
  return av_interleaved_write_frame(format, packet);
}

bool flush_encoder(AVFormatContext* fmt_ctx,
                   AVCodecContext* enc_ctx,
                   AVStream* stream) {
  int err = avcodec_send_frame(enc_ctx, nullptr);
  if (err < 0) return false;
  AVPacket* pkt = av_packet_alloc();
  if (!pkt) return false;
  while (true) {
    int r = avcodec_receive_packet(enc_ctx, pkt);
    if (r == AVERROR_EOF || r == AVERROR(EAGAIN)) {
      break;
    }
    if (r < 0) {
      av_packet_free(&pkt);
      return false;
    }
    if (write_encoder_packet(fmt_ctx, enc_ctx, stream, pkt) < 0) {
      av_packet_unref(pkt);
      av_packet_free(&pkt);
      return false;
    }
    av_packet_unref(pkt);
  }
  av_packet_free(&pkt);
  return true;
}

void run_export_job(VexExportJob* job) {
  const auto start_clock = std::chrono::steady_clock::now();
  job->state.store(1);

  // Ensure even dimensions for H.264 / YUV420P
  const int32_t out_w = std::max(16, job->width & ~1);
  const int32_t out_h = std::max(16, job->height & ~1);

  AVFormatContext* fmt_ctx = nullptr;
  if (avformat_alloc_output_context2(&fmt_ctx, nullptr, "mp4",
                                     job->output_path.c_str()) < 0 ||
      !fmt_ctx) {
    set_error(job, "Failed to allocate MP4 output format context");
    job->state.store(4);
    return;
  }

  const bool global_header =
      (fmt_ctx->oformat->flags & AVFMT_GLOBALHEADER) != 0;

  std::vector<const char*> candidates;
  if (job->preferred_encoder != "auto" && !job->preferred_encoder.empty()) {
    candidates.push_back(job->preferred_encoder.c_str());
  }
  candidates.push_back("h264_nvenc");
  candidates.push_back("h264_qsv");
  candidates.push_back("h264_amf");
  candidates.push_back("h264_mf");
  candidates.push_back("libopenh264");
  candidates.push_back("mpeg4");

  const AVCodec* v_codec = nullptr;
  AVCodecContext* v_ctx = nullptr;
  std::string chosen_v_name;
  for (const char* name : candidates) {
    if (try_open_video_encoder(name, out_w, out_h, job->fps_num, job->fps_den,
                               job->video_bitrate_kbps, global_header, &v_codec,
                               &v_ctx)) {
      chosen_v_name = name;
      break;
    }
  }
  if (!v_ctx) {
    set_error(job, "No compatible LGPL H.264/MPEG4 video encoder available");
    avformat_free_context(fmt_ctx);
    job->state.store(4);
    return;
  }

  {
    std::lock_guard<std::mutex> lock(job->info_mu);
    job->selected_encoder = chosen_v_name;
  }

  AVStream* v_stream = avformat_new_stream(fmt_ctx, nullptr);
  if (!v_stream ||
      avcodec_parameters_from_context(v_stream->codecpar, v_ctx) < 0) {
    set_error(job, "Failed to initialize output video stream");
    avcodec_free_context(&v_ctx);
    avformat_free_context(fmt_ctx);
    job->state.store(4);
    return;
  }
  v_stream->time_base = v_ctx->time_base;

  // Audio encoder: LGPL native AAC, fallback to aac_mf
  const AVCodec* a_codec = avcodec_find_encoder_by_name("aac");
  if (!a_codec) a_codec = avcodec_find_encoder_by_name("aac_mf");
  AVCodecContext* a_ctx = nullptr;
  AVStream* a_stream = nullptr;
  SwrContext* a_swr = nullptr;

  if (a_codec) {
    a_ctx = avcodec_alloc_context3(a_codec);
    if (a_ctx) {
      a_ctx->sample_rate = vexumi::AudioMixer::kSampleRate;
      av_channel_layout_default(&a_ctx->ch_layout, 2);
      a_ctx->sample_fmt = choose_audio_sample_fmt(a_codec);
      a_ctx->bit_rate = static_cast<int64_t>(job->audio_bitrate_kbps) * 1000LL;
      a_ctx->time_base = AVRational{1, vexumi::AudioMixer::kSampleRate};
      if (global_header) a_ctx->flags |= AV_CODEC_FLAG_GLOBAL_HEADER;
      if (avcodec_open2(a_ctx, a_codec, nullptr) >= 0) {
        a_stream = avformat_new_stream(fmt_ctx, nullptr);
        if (a_stream &&
            avcodec_parameters_from_context(a_stream->codecpar, a_ctx) >= 0) {
          a_stream->time_base = a_ctx->time_base;
          AVChannelLayout ch;
          av_channel_layout_default(&ch, 2);
          swr_alloc_set_opts2(&a_swr, &ch, a_ctx->sample_fmt,
                              vexumi::AudioMixer::kSampleRate, &ch,
                              AV_SAMPLE_FMT_FLT,
                              vexumi::AudioMixer::kSampleRate, 0, nullptr);
          if (a_swr) swr_init(a_swr);
        } else {
          avcodec_free_context(&a_ctx);
        }
      } else {
        avcodec_free_context(&a_ctx);
      }
    }
  }

  if (!(fmt_ctx->oformat->flags & AVFMT_NOFILE)) {
    if (avio_open(&fmt_ctx->pb, job->output_path.c_str(), AVIO_FLAG_WRITE) < 0) {
      set_error(job, "Failed to open output MP4 file for writing");
      if (a_swr) swr_free(&a_swr);
      if (a_ctx) avcodec_free_context(&a_ctx);
      avcodec_free_context(&v_ctx);
      avformat_free_context(fmt_ctx);
      job->state.store(4);
      return;
    }
  }

  AVDictionary* mux_opts = nullptr;
  av_dict_set(&mux_opts, "movflags", "+faststart", 0);
  if (avformat_write_header(fmt_ctx, &mux_opts) < 0) {
    av_dict_free(&mux_opts);
    set_error(job, "Failed to write MP4 header");
    if (!(fmt_ctx->oformat->flags & AVFMT_NOFILE)) avio_closep(&fmt_ctx->pb);
    if (a_swr) swr_free(&a_swr);
    if (a_ctx) avcodec_free_context(&a_ctx);
    avcodec_free_context(&v_ctx);
    avformat_free_context(fmt_ctx);
    job->state.store(4);
    return;
  }
  av_dict_free(&mux_opts);

  const int64_t dur_us = std::max<int64_t>(1, job->snapshot.total_duration_us);
  const int64_t total_frames = std::max<int64_t>(
      1, vexumi::us_to_frame_index(dur_us, job->fps_num, job->fps_den));
  job->total_frames.store(total_frames);

  SwsContext* sws = sws_getContext(out_w, out_h, AV_PIX_FMT_BGRA, out_w, out_h,
                                   v_ctx->pix_fmt, SWS_BILINEAR, nullptr,
                                   nullptr, nullptr);
  AVFrame* v_frame = av_frame_alloc();
  v_frame->format = v_ctx->pix_fmt;
  v_frame->width = out_w;
  v_frame->height = out_h;
  av_frame_get_buffer(v_frame, 32);

  AVPacket* pkt = av_packet_alloc();
  vexumi::MediaDecoderPool export_pool(false);  // Software decode in export for reliability
  vexumi::FrameCache export_cache(192ULL * 1024 * 1024);
  vexumi::TextRenderer export_text;
  vexumi::CompositorCpu compositor;
  vexumi::AudioMixer audio_mixer;
  std::vector<uint8_t> bgra_buf;

  const int32_t a_frame_samples =
      (a_ctx && a_ctx->frame_size > 0) ? a_ctx->frame_size : 1024;
  int64_t next_audio_sample = 0;
  const int64_t total_audio_samples =
      (dur_us * vexumi::AudioMixer::kSampleRate) / 1000000LL;
  AVFrame* a_frame = nullptr;
  if (a_ctx) {
    a_frame = av_frame_alloc();
    a_frame->format = a_ctx->sample_fmt;
    av_channel_layout_default(&a_frame->ch_layout, 2);
    a_frame->sample_rate = vexumi::AudioMixer::kSampleRate;
    a_frame->nb_samples = a_frame_samples;
    av_frame_get_buffer(a_frame, 0);
  }
  std::vector<float> audio_interleaved(static_cast<size_t>(a_frame_samples) * 2);

  bool failed = false;
  for (int64_t fi = 0; fi < total_frames; ++fi) {
    if (job->cancel_requested.load()) break;

    const int64_t frame_t_us =
        vexumi::frame_index_to_us(fi, job->fps_num, job->fps_den);
    if (!compositor.render_frame(job->snapshot, frame_t_us, out_w, out_h,
                                 export_pool, &export_cache, export_text,
                                 bgra_buf)) {
      set_error(job, "Compositor render failure during export");
      failed = true;
      break;
    }

    av_frame_make_writable(v_frame);
    const uint8_t* src_slices[4] = {bgra_buf.data(), nullptr, nullptr, nullptr};
    int src_strides[4] = {out_w * 4, 0, 0, 0};
    sws_scale(sws, src_slices, src_strides, 0, out_h, v_frame->data,
              v_frame->linesize);
    v_frame->pts = fi;

    if (avcodec_send_frame(v_ctx, v_frame) < 0) {
      set_error(job, "Video encoder send_frame failed");
      failed = true;
      break;
    }
    while (true) {
      int r = avcodec_receive_packet(v_ctx, pkt);
      if (r == AVERROR(EAGAIN) || r == AVERROR_EOF) break;
      if (r < 0) {
        set_error(job, "Video encoder receive_packet failed");
        failed = true;
        break;
      }
      if (write_encoder_packet(fmt_ctx, v_ctx, v_stream, pkt) < 0) {
        av_packet_unref(pkt);
        set_error(job, "Failed writing video packet to MP4");
        failed = true;
        break;
      }
      av_packet_unref(pkt);
    }
    if (failed) break;

    // Interleave matching audio up to this frame's end timestamp
    if (a_ctx && a_frame && a_swr) {
      const int64_t next_frame_us =
          vexumi::frame_index_to_us(fi + 1, job->fps_num, job->fps_den);
      const int64_t target_audio_sample = std::min(
          total_audio_samples,
          (next_frame_us * vexumi::AudioMixer::kSampleRate) / 1000000LL);
      while (next_audio_sample < target_audio_sample) {
        int64_t chunk_start_us =
            (next_audio_sample * 1000000LL) / vexumi::AudioMixer::kSampleRate;
        audio_mixer.mix_block(job->snapshot, chunk_start_us, a_frame_samples,
                              export_pool, audio_interleaved.data());
        av_frame_make_writable(a_frame);
        const uint8_t* in_planes[1] = {
            reinterpret_cast<const uint8_t*>(audio_interleaved.data())};
        swr_convert(a_swr, a_frame->data, a_frame_samples, in_planes,
                    a_frame_samples);
        a_frame->pts = next_audio_sample;
        if (avcodec_send_frame(a_ctx, a_frame) >= 0) {
          while (true) {
            int r = avcodec_receive_packet(a_ctx, pkt);
            if (r == AVERROR(EAGAIN) || r == AVERROR_EOF || r < 0) break;
            if (write_encoder_packet(fmt_ctx, a_ctx, a_stream, pkt) < 0) {
              set_error(job, "Failed writing audio packet to MP4");
              failed = true;
            }
            av_packet_unref(pkt);
            if (failed) break;
          }
        }
        next_audio_sample += a_frame_samples;
        if (failed) break;
      }
    }
    if (failed) break;

    job->current_frame.store(fi + 1);
    job->progress.store(static_cast<double>(fi + 1) /
                        static_cast<double>(total_frames));
    job->elapsed_ms.store(
        std::chrono::duration_cast<std::chrono::milliseconds>(
            std::chrono::steady_clock::now() - start_clock)
            .count());
  }

  if (!failed && !job->cancel_requested.load()) {
    if (!flush_encoder(fmt_ctx, v_ctx, v_stream) ||
        (a_ctx && !flush_encoder(fmt_ctx, a_ctx, a_stream)) ||
        av_write_trailer(fmt_ctx) < 0) {
      set_error(job, "Failed finalizing exported MP4");
      failed = true;
    }
  }

  if (a_frame) av_frame_free(&a_frame);
  if (a_swr) swr_free(&a_swr);
  if (a_ctx) avcodec_free_context(&a_ctx);
  av_packet_free(&pkt);
  av_frame_free(&v_frame);
  sws_freeContext(sws);
  avcodec_free_context(&v_ctx);
  if (!(fmt_ctx->oformat->flags & AVFMT_NOFILE)) avio_closep(&fmt_ctx->pb);
  avformat_free_context(fmt_ctx);

  job->elapsed_ms.store(
      std::chrono::duration_cast<std::chrono::milliseconds>(
          std::chrono::steady_clock::now() - start_clock)
          .count());

  if (job->cancel_requested.load()) {
    std::remove(job->output_path.c_str());
    job->state.store(3);
  } else if (failed) {
    job->state.store(4);
  } else {
    job->progress.store(1.0);
    job->state.store(2);
  }
}

}  // namespace

extern "C" VEXUMI_API VexExportJob* vex_export_start(
    VexEngine* /*engine*/,
    const char* export_spec_json) {
  if (!export_spec_json) return nullptr;
  auto* job = new VexExportJob();
  try {
    auto j = nlohmann::json::parse(export_spec_json);
    job->output_path = j.value("outputPath", "");
    job->width = j.value("width", 1920);
    job->height = j.value("height", 1080);
    job->fps_num = std::max(1, j.value("fpsNum", 30));
    job->fps_den = std::max(1, j.value("fpsDen", 1));
    job->video_bitrate_kbps = std::max(500, j.value("videoBitrateKbps", 8000));
    job->audio_bitrate_kbps = std::max(64, j.value("audioBitrateKbps", 192));
    job->preferred_encoder = j.value("preferredEncoder", "auto");

    std::string timeline_json_str;
    if (j.contains("timeline") && j["timeline"].is_object()) {
      timeline_json_str = j["timeline"].dump();
    } else {
      timeline_json_str = export_spec_json;
    }

    std::string parse_err;
    if (job->output_path.empty() ||
        !vexumi::TimelineSnapshot::parse_from_json(timeline_json_str,
                                                   job->snapshot, parse_err)) {
      set_error(job, parse_err.empty() ? "Invalid export specification"
                                       : parse_err);
      job->state.store(4);
      return job;
    }

    job->state.store(1);
    job->worker = std::thread(run_export_job, job);
    return job;
  } catch (const std::exception& ex) {
    set_error(job, ex.what());
    job->state.store(4);
    return job;
  }
}

extern "C" VEXUMI_API void vex_export_poll(VexExportJob* job,
                                           VexExportStatus* out_status) {
  if (!out_status) return;
  std::memset(out_status, 0, sizeof(*out_status));
  if (!job) return;
  out_status->state = job->state.load();
  out_status->progress = job->progress.load();
  out_status->current_frame = job->current_frame.load();
  out_status->total_frames = job->total_frames.load();
  out_status->elapsed_ms = job->elapsed_ms.load();
  std::lock_guard<std::mutex> lock(job->info_mu);
  std::snprintf(out_status->selected_encoder, sizeof(out_status->selected_encoder),
                "%s", job->selected_encoder.c_str());
  std::snprintf(out_status->error_message, sizeof(out_status->error_message),
                "%s", job->error_message.c_str());
}

extern "C" VEXUMI_API void vex_export_cancel(VexExportJob* job) {
  if (job) {
    job->cancel_requested.store(true);
  }
}

extern "C" VEXUMI_API void vex_export_destroy(VexExportJob* job) {
  delete job;
}

extern "C" VEXUMI_API int32_t vex_get_available_h264_encoders(char* out_buf,
                                                              int32_t buf_size) {
  static const char* kEncoders[] = {"h264_nvenc", "h264_qsv", "h264_amf",
                                    "h264_mf", "libopenh264"};
  std::string found;
  for (const char* name : kEncoders) {
    if (avcodec_find_encoder_by_name(name)) {
      if (!found.empty()) found += ",";
      found += name;
    }
  }
  if (out_buf && buf_size > 0) {
    std::snprintf(out_buf, static_cast<size_t>(buf_size), "%s", found.c_str());
  }
  return static_cast<int32_t>(found.size());
}
