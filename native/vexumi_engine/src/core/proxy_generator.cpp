#include "vexumi_engine.h"

#include <algorithm>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <string>
#include <vector>

extern "C" {
#include <libavcodec/avcodec.h>
#include <libavcodec/packet.h>
#include <libavformat/avformat.h>
#include <libavutil/avutil.h>
#include <libavutil/opt.h>
#include <libswscale/swscale.h>
}

#include "rational_time.hpp"

namespace {

AVPixelFormat choose_proxy_pix_fmt(const AVCodec* codec) {
#if LIBAVCODEC_VERSION_MAJOR >= 61
  const enum AVPixelFormat* fmts = nullptr;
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
  (void)codec;
  return AV_PIX_FMT_YUV420P;
}

bool try_open_proxy_encoder(const char* name,
                            int32_t width,
                            int32_t height,
                            AVRational fps,
                            bool global_header,
                            const AVCodec** out_codec,
                            AVCodecContext** out_ctx) {
  const AVCodec* codec = avcodec_find_encoder_by_name(name);
  if (!codec) return false;
  AVCodecContext* ctx = avcodec_alloc_context3(codec);
  if (!ctx) return false;

  ctx->width = width;
  ctx->height = height;
  ctx->time_base = AVRational{1, 1000};
  ctx->framerate = fps;
  ctx->pix_fmt = choose_proxy_pix_fmt(codec);
  ctx->bit_rate = 1800000;
  ctx->gop_size = 15;
  ctx->max_b_frames = 0;
  if (global_header) {
    ctx->flags |= AV_CODEC_FLAG_GLOBAL_HEADER;
  }

  AVDictionary* opts = nullptr;
  if (std::strcmp(name, "h264_nvenc") == 0) {
    av_dict_set(&opts, "preset", "p1", 0);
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

bool drain_proxy_packets(AVFormatContext* out_fmt,
                         AVCodecContext* enc_ctx,
                         AVStream* out_stream,
                         AVPacket* pkt) {
  while (true) {
    int r = avcodec_receive_packet(enc_ctx, pkt);
    if (r == AVERROR(EAGAIN) || r == AVERROR_EOF) {
      return true;
    }
    if (r < 0) {
      return false;
    }
    av_packet_rescale_ts(pkt, enc_ctx->time_base, out_stream->time_base);
    pkt->stream_index = out_stream->index;
    int wr = av_interleaved_write_frame(out_fmt, pkt);
    av_packet_unref(pkt);
    if (wr < 0) return false;
  }
}

}  // namespace

extern "C" VEXUMI_API bool vex_generate_proxy_mp4(const char* src_path,
                                                   const char* out_proxy_path,
                                                   int32_t max_height) {
  if (!src_path || !out_proxy_path || src_path[0] == '\0' ||
      out_proxy_path[0] == '\0') {
    return false;
  }

  namespace fs = std::filesystem;
  std::error_code ec;
  fs::path out_p(out_proxy_path);
  if (out_p.has_parent_path()) {
    fs::create_directories(out_p.parent_path(), ec);
  }
  const std::string tmp_path = std::string(out_proxy_path) + ".tmp.mp4";
  std::remove(tmp_path.c_str());

  AVFormatContext* in_fmt = nullptr;
  if (avformat_open_input(&in_fmt, src_path, nullptr, nullptr) < 0) {
    return false;
  }
  if (avformat_find_stream_info(in_fmt, nullptr) < 0) {
    avformat_close_input(&in_fmt);
    return false;
  }

  const AVCodec* dec = nullptr;
  int v_idx = av_find_best_stream(in_fmt, AVMEDIA_TYPE_VIDEO, -1, -1, &dec, 0);
  if (v_idx < 0 || !dec) {
    avformat_close_input(&in_fmt);
    return false;
  }

  AVStream* in_vs = in_fmt->streams[v_idx];
  const int32_t src_w = in_vs->codecpar->width;
  const int32_t src_h = in_vs->codecpar->height;
  if (src_w <= 0 || src_h <= 0) {
    avformat_close_input(&in_fmt);
    return false;
  }

  const int32_t cap_h = std::max(120, max_height);
  int32_t dst_h = std::min(src_h, cap_h);
  int32_t dst_w = static_cast<int32_t>(
      std::llround(static_cast<double>(src_w) * dst_h / src_h));
  dst_w = std::max(64, (dst_w + 1) & ~1);
  dst_h = std::max(64, (dst_h + 1) & ~1);

  AVCodecContext* dec_ctx = avcodec_alloc_context3(dec);
  if (!dec_ctx || avcodec_parameters_to_context(dec_ctx, in_vs->codecpar) < 0) {
    if (dec_ctx) avcodec_free_context(&dec_ctx);
    avformat_close_input(&in_fmt);
    return false;
  }
  dec_ctx->thread_count = 0;
  if (avcodec_open2(dec_ctx, dec, nullptr) < 0) {
    avcodec_free_context(&dec_ctx);
    avformat_close_input(&in_fmt);
    return false;
  }

  AVFormatContext* out_fmt = nullptr;
  if (avformat_alloc_output_context2(&out_fmt, nullptr, "mp4",
                                     tmp_path.c_str()) < 0 ||
      !out_fmt) {
    avcodec_free_context(&dec_ctx);
    avformat_close_input(&in_fmt);
    return false;
  }

  const bool global_header =
      (out_fmt->oformat->flags & AVFMT_GLOBALHEADER) != 0;
  AVRational src_fps = av_guess_frame_rate(in_fmt, in_vs, nullptr);
  if (src_fps.num <= 0 || src_fps.den <= 0) {
    src_fps = AVRational{30, 1};
  }

  static const char* kCandidates[] = {
      "h264_nvenc", "h264_qsv", "h264_amf", "h264_mf", "libopenh264", "mpeg4"};
  const AVCodec* enc = nullptr;
  AVCodecContext* enc_ctx = nullptr;
  for (const char* name : kCandidates) {
    if (try_open_proxy_encoder(name, dst_w, dst_h, src_fps, global_header, &enc,
                               &enc_ctx)) {
      break;
    }
  }
  if (!enc_ctx) {
    avformat_free_context(out_fmt);
    avcodec_free_context(&dec_ctx);
    avformat_close_input(&in_fmt);
    return false;
  }

  AVStream* out_vs = avformat_new_stream(out_fmt, nullptr);
  if (!out_vs ||
      avcodec_parameters_from_context(out_vs->codecpar, enc_ctx) < 0) {
    avcodec_free_context(&enc_ctx);
    avformat_free_context(out_fmt);
    avcodec_free_context(&dec_ctx);
    avformat_close_input(&in_fmt);
    return false;
  }
  out_vs->time_base = enc_ctx->time_base;

  // Preserve orientation metadata side data (e.g. mobile vertical recordings)
  const AVPacketSideData* rot_sd = av_packet_side_data_get(
      in_vs->codecpar->coded_side_data, in_vs->codecpar->nb_coded_side_data,
      AV_PKT_DATA_DISPLAYMATRIX);
  if (rot_sd && rot_sd->data && rot_sd->size > 0) {
    AVPacketSideData* dst_sd = av_packet_side_data_new(
        &out_vs->codecpar->coded_side_data,
        &out_vs->codecpar->nb_coded_side_data,
        AV_PKT_DATA_DISPLAYMATRIX, rot_sd->size, 0);
    if (dst_sd) {
      std::memcpy(dst_sd->data, rot_sd->data, rot_sd->size);
    }
  }

  if (!(out_fmt->oformat->flags & AVFMT_NOFILE)) {
    if (avio_open(&out_fmt->pb, tmp_path.c_str(), AVIO_FLAG_WRITE) < 0) {
      avcodec_free_context(&enc_ctx);
      avformat_free_context(out_fmt);
      avcodec_free_context(&dec_ctx);
      avformat_close_input(&in_fmt);
      return false;
    }
  }

  AVDictionary* mux_opts = nullptr;
  av_dict_set(&mux_opts, "movflags", "+faststart", 0);
  if (avformat_write_header(out_fmt, &mux_opts) < 0) {
    av_dict_free(&mux_opts);
    if (!(out_fmt->oformat->flags & AVFMT_NOFILE)) avio_closep(&out_fmt->pb);
    avcodec_free_context(&enc_ctx);
    avformat_free_context(out_fmt);
    avcodec_free_context(&dec_ctx);
    avformat_close_input(&in_fmt);
    std::remove(tmp_path.c_str());
    return false;
  }
  av_dict_free(&mux_opts);

  AVFrame* dec_frame = av_frame_alloc();
  AVFrame* enc_frame = av_frame_alloc();
  enc_frame->format = enc_ctx->pix_fmt;
  enc_frame->width = dst_w;
  enc_frame->height = dst_h;
  av_frame_get_buffer(enc_frame, 32);

  AVPacket* in_pkt = av_packet_alloc();
  AVPacket* out_pkt = av_packet_alloc();
  SwsContext* sws = nullptr;
  int last_sws_w = 0;
  int last_sws_h = 0;
  int last_sws_fmt = -1;
  int64_t last_pts_ms = -1;
  bool ok = true;
  bool eof = false;

  while (ok) {
    int recv = avcodec_receive_frame(dec_ctx, dec_frame);
    if (recv == 0) {
      const auto src_fmt = static_cast<AVPixelFormat>(dec_frame->format);
      if (!sws || last_sws_w != dec_frame->width ||
          last_sws_h != dec_frame->height || last_sws_fmt != dec_frame->format) {
        sws = sws_getCachedContext(sws, dec_frame->width, dec_frame->height,
                                   src_fmt, dst_w, dst_h, enc_ctx->pix_fmt,
                                   SWS_BILINEAR, nullptr, nullptr, nullptr);
        last_sws_w = dec_frame->width;
        last_sws_h = dec_frame->height;
        last_sws_fmt = dec_frame->format;
      }
      if (!sws) {
        ok = false;
        break;
      }

      av_frame_make_writable(enc_frame);
      sws_scale(sws, dec_frame->data, dec_frame->linesize, 0, dec_frame->height,
                enc_frame->data, enc_frame->linesize);

      int64_t pts = dec_frame->best_effort_timestamp;
      if (pts == AV_NOPTS_VALUE) pts = dec_frame->pts;
      int64_t pts_us = (pts != AV_NOPTS_VALUE)
                           ? vexumi::pts_to_us(pts, in_vs->time_base)
                           : (last_pts_ms + 33) * 1000LL;
      int64_t pts_ms = std::max<int64_t>(last_pts_ms + 1, pts_us / 1000LL);
      last_pts_ms = pts_ms;
      enc_frame->pts = pts_ms;

      if (avcodec_send_frame(enc_ctx, enc_frame) < 0 ||
          !drain_proxy_packets(out_fmt, enc_ctx, out_vs, out_pkt)) {
        ok = false;
        break;
      }
      continue;
    }
    if (recv == AVERROR_EOF || eof) {
      break;
    }
    int rd = av_read_frame(in_fmt, in_pkt);
    if (rd < 0) {
      eof = true;
      avcodec_send_packet(dec_ctx, nullptr);
      continue;
    }
    if (in_pkt->stream_index == v_idx) {
      avcodec_send_packet(dec_ctx, in_pkt);
    }
    av_packet_unref(in_pkt);
  }

  if (ok) {
    avcodec_send_frame(enc_ctx, nullptr);
    ok = drain_proxy_packets(out_fmt, enc_ctx, out_vs, out_pkt);
    if (ok && av_write_trailer(out_fmt) < 0) {
      ok = false;
    }
  }

  if (sws) sws_freeContext(sws);
  av_packet_free(&out_pkt);
  av_packet_free(&in_pkt);
  av_frame_free(&enc_frame);
  av_frame_free(&dec_frame);
  if (!(out_fmt->oformat->flags & AVFMT_NOFILE)) avio_closep(&out_fmt->pb);
  avcodec_free_context(&enc_ctx);
  avformat_free_context(out_fmt);
  avcodec_free_context(&dec_ctx);
  avformat_close_input(&in_fmt);

  if (!ok) {
    std::remove(tmp_path.c_str());
    return false;
  }

  std::remove(out_proxy_path);
  fs::rename(tmp_path, out_p, ec);
  return !ec && fs::exists(out_p);
}
