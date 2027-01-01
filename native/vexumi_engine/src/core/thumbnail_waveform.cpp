#include "vexumi_engine.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <memory>
#include <vector>

extern "C" {
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/avutil.h>
#include <libavutil/channel_layout.h>
#include <libavutil/imgutils.h>
#include <libswresample/swresample.h>
#include <libswscale/swscale.h>
}

#include "media_decoder.hpp"
#include "rational_time.hpp"

extern "C" VEXUMI_API bool vex_extract_thumbnail_png(const char* file_path,
                                                     int64_t timestamp_us,
                                                     int32_t max_width,
                                                     int32_t max_height,
                                                     const char* out_png_path) {
  if (!file_path || !out_png_path || max_width <= 0 || max_height <= 0) {
    return false;
  }

  VexMediaInfo info{};
  if (!vex_probe_media(file_path, &info) || !info.has_video) {
    return false;
  }

  const bool is_image = (info.media_type == VEX_MEDIA_IMAGE);
  vexumi::VideoSourceDecoder dec(file_path, is_image, false,
                                 /*max_sw_threads=*/2);
  if (!dec.is_open()) return false;

  int64_t target_us = is_image ? 0 : std::max<int64_t>(0, timestamp_us);
  if (!is_image && info.duration_us > 0 && target_us >= info.duration_us) {
    target_us = info.duration_us / 2;
  }

  auto bgra = dec.decode_frame_at(target_us, nullptr, max_width, max_height);
  if (!bgra || bgra->width <= 0 || bgra->height <= 0) return false;

  const double scale = std::min(
      static_cast<double>(max_width) / static_cast<double>(bgra->width),
      static_cast<double>(max_height) / static_cast<double>(bgra->height));
  const int32_t dst_w = std::max(2, static_cast<int32_t>(std::lround(bgra->width * scale)));
  const int32_t dst_h = std::max(2, static_cast<int32_t>(std::lround(bgra->height * scale)));

  SwsContext* sws = sws_getContext(bgra->width, bgra->height, AV_PIX_FMT_BGRA,
                                   dst_w, dst_h, AV_PIX_FMT_RGBA, SWS_BILINEAR,
                                   nullptr, nullptr, nullptr);
  if (!sws) return false;

  const AVCodec* png_codec = avcodec_find_encoder(AV_CODEC_ID_PNG);
  if (!png_codec) {
    sws_freeContext(sws);
    return false;
  }

  AVCodecContext* enc_ctx = avcodec_alloc_context3(png_codec);
  if (!enc_ctx) {
    sws_freeContext(sws);
    return false;
  }
  enc_ctx->width = dst_w;
  enc_ctx->height = dst_h;
  enc_ctx->pix_fmt = AV_PIX_FMT_RGBA;
  enc_ctx->time_base = AVRational{1, 25};

  if (avcodec_open2(enc_ctx, png_codec, nullptr) < 0) {
    avcodec_free_context(&enc_ctx);
    sws_freeContext(sws);
    return false;
  }

  AVFrame* out_frame = av_frame_alloc();
  out_frame->format = AV_PIX_FMT_RGBA;
  out_frame->width = dst_w;
  out_frame->height = dst_h;
  if (av_frame_get_buffer(out_frame, 32) < 0) {
    av_frame_free(&out_frame);
    avcodec_free_context(&enc_ctx);
    sws_freeContext(sws);
    return false;
  }

  const uint8_t* src_slices[4] = {bgra->pixels.data(), nullptr, nullptr, nullptr};
  int src_strides[4] = {bgra->width * 4, 0, 0, 0};
  sws_scale(sws, src_slices, src_strides, 0, bgra->height, out_frame->data,
            out_frame->linesize);
  out_frame->pts = 0;

  bool ok = false;
  AVPacket* pkt = av_packet_alloc();
  if (pkt && avcodec_send_frame(enc_ctx, out_frame) >= 0) {
    if (avcodec_receive_packet(enc_ctx, pkt) >= 0) {
      FILE* f = std::fopen(out_png_path, "wb");
      if (f) {
        ok = (std::fwrite(pkt->data, 1, static_cast<size_t>(pkt->size), f) ==
              static_cast<size_t>(pkt->size));
        std::fclose(f);
      }
      av_packet_unref(pkt);
    }
  }

  if (pkt) av_packet_free(&pkt);
  av_frame_free(&out_frame);
  avcodec_free_context(&enc_ctx);
  sws_freeContext(sws);
  return ok;
}

extern "C" VEXUMI_API bool vex_extract_waveform_peaks(const char* file_path,
                                                      int32_t bucket_count,
                                                      float* out_peaks) {
  if (!file_path || bucket_count <= 0 || !out_peaks) return false;
  std::fill(out_peaks, out_peaks + bucket_count, 0.0f);

  AVFormatContext* fmt = nullptr;
  if (avformat_open_input(&fmt, file_path, nullptr, nullptr) < 0) {
    return false;
  }
  if (avformat_find_stream_info(fmt, nullptr) < 0) {
    avformat_close_input(&fmt);
    return false;
  }
  const AVCodec* dec = nullptr;
  int a_idx = av_find_best_stream(fmt, AVMEDIA_TYPE_AUDIO, -1, -1, &dec, 0);
  if (a_idx < 0 || !dec) {
    avformat_close_input(&fmt);
    return false;
  }

  AVStream* as = fmt->streams[a_idx];
  AVCodecContext* ctx = avcodec_alloc_context3(dec);
  if (!ctx || avcodec_parameters_to_context(ctx, as->codecpar) < 0 ||
      avcodec_open2(ctx, dec, nullptr) < 0) {
    if (ctx) avcodec_free_context(&ctx);
    avformat_close_input(&fmt);
    return false;
  }

  int64_t duration_us = 0;
  if (fmt->duration != AV_NOPTS_VALUE && fmt->duration > 0) {
    duration_us = av_rescale_q(fmt->duration, AV_TIME_BASE_Q,
                               AVRational{1, 1000000});
  } else if (as->duration != AV_NOPTS_VALUE && as->duration > 0) {
    duration_us = vexumi::pts_to_us(as->duration, as->time_base);
  }
  if (duration_us <= 0) duration_us = 10000000;

  // Downsample to mono 8kHz float for fast waveform analysis
  AVChannelLayout out_ch;
  av_channel_layout_default(&out_ch, 1);
  AVChannelLayout in_ch = ctx->ch_layout;
  if (in_ch.nb_channels <= 0) av_channel_layout_default(&in_ch, 2);

  SwrContext* swr = nullptr;
  if (swr_alloc_set_opts2(&swr, &out_ch, AV_SAMPLE_FMT_FLT, 8000, &in_ch,
                          ctx->sample_fmt, ctx->sample_rate, 0, nullptr) < 0 ||
      !swr || swr_init(swr) < 0) {
    if (swr) swr_free(&swr);
    avcodec_free_context(&ctx);
    avformat_close_input(&fmt);
    return false;
  }

  AVFrame* frame = av_frame_alloc();
  AVPacket* pkt = av_packet_alloc();
  int64_t total_samples_est = std::max<int64_t>(1, (duration_us * 8000LL) / 1000000LL);
  int64_t processed_samples = 0;

  while (av_read_frame(fmt, pkt) >= 0) {
    if (pkt->stream_index == a_idx) {
      if (avcodec_send_packet(ctx, pkt) >= 0) {
        while (avcodec_receive_frame(ctx, frame) >= 0) {
          int out_n = swr_get_out_samples(swr, frame->nb_samples) + 16;
          std::vector<float> mono(static_cast<size_t>(out_n));
          uint8_t* dst[1] = {reinterpret_cast<uint8_t*>(mono.data())};
          int got = swr_convert(
              swr, dst, out_n,
              const_cast<const uint8_t**>(frame->extended_data),
              frame->nb_samples);
          for (int i = 0; i < got; ++i) {
            int32_t b = static_cast<int32_t>(
                ((processed_samples + i) * bucket_count) / total_samples_est);
            b = std::clamp(b, 0, bucket_count - 1);
            float v = std::abs(mono[static_cast<size_t>(i)]);
            if (v > out_peaks[b]) out_peaks[b] = std::min(1.0f, v);
          }
          processed_samples += got;
        }
      }
    }
    av_packet_unref(pkt);
  }

  av_packet_free(&pkt);
  av_frame_free(&frame);
  swr_free(&swr);
  avcodec_free_context(&ctx);
  avformat_close_input(&fmt);
  return true;
}
