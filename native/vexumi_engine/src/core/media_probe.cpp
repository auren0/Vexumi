#include "vexumi_engine.h"

#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <string>
#include <memory>

extern "C" {
#include <libavcodec/avcodec.h>
#include <libavcodec/packet.h>
#include <libavformat/avformat.h>
#include <libavutil/avutil.h>
#include <libavutil/display.h>
}

namespace {

void copy_str(char* dst, size_t dst_size, const char* src) {
  if (!dst || dst_size == 0) return;
  if (!src) {
    dst[0] = '\0';
    return;
  }
  std::snprintf(dst, dst_size, "%s", src);
}

std::string to_lower_ext(const std::string& path) {
  auto dot = path.find_last_of('.');
  if (dot == std::string::npos) return {};
  std::string ext = path.substr(dot);
  for (auto& ch : ext) {
    ch = static_cast<char>(std::tolower(static_cast<unsigned char>(ch)));
  }
  return ext;
}

bool is_image_format_or_ext(const AVFormatContext* fmt, const std::string& path) {
  std::string ext = to_lower_ext(path);
  if (ext == ".png" || ext == ".jpg" || ext == ".jpeg" || ext == ".bmp" ||
      ext == ".webp" || ext == ".tga" || ext == ".tif" || ext == ".tiff") {
    return true;
  }
  if (fmt && fmt->iformat && fmt->iformat->name) {
    std::string name = fmt->iformat->name;
    if (name.find("image2") != std::string::npos ||
        name.find("_pipe") != std::string::npos) {
      return true;
    }
  }
  return false;
}

int32_t normalize_rotation_deg(const AVStream* stream) {
  if (!stream || !stream->codecpar) return 0;
  const AVPacketSideData* sd = av_packet_side_data_get(
      stream->codecpar->coded_side_data, stream->codecpar->nb_coded_side_data,
      AV_PKT_DATA_DISPLAYMATRIX);
  if (!sd || sd->size < 9 * sizeof(int32_t)) return 0;
  double theta = -av_display_rotation_get(reinterpret_cast<const int32_t*>(sd->data));
  if (std::isnan(theta)) return 0;
  int deg = static_cast<int>(std::llround(theta)) % 360;
  if (deg < 0) deg += 360;
  // Snap to nearest 90-degree step when close
  if (std::abs(deg - 90) <= 2) return 90;
  if (std::abs(deg - 180) <= 2) return 180;
  if (std::abs(deg - 270) <= 2) return 270;
  return 0;
}

bool has_complete_mp4_boxes(const char* path) {
  AVIOContext* raw = nullptr;
  AVDictionary* options = nullptr;
  av_dict_set(&options, "protocol_whitelist", "file", 0);
  const int opened = avio_open2(&raw, path, AVIO_FLAG_READ, nullptr, &options);
  av_dict_free(&options);
  if (opened < 0) return false;
  auto close = [](AVIOContext* io) { avio_closep(&io); };
  const std::unique_ptr<AVIOContext, decltype(close)> io(raw, close);
  const int64_t length = avio_size(io.get());
  bool has_type = false, has_movie = false, has_media = false;
  for (int64_t pos = 0; pos < length;) {
    const auto left = static_cast<uint64_t>(length - pos);
    if (left < 8 || avio_seek(io.get(), pos, SEEK_SET) != pos) return false;
    uint64_t size = avio_rb32(io.get());
    const auto tag = avio_rl32(io.get());
    uint64_t header_size = 8;
    if (size == 1) {
      if (left < 16) return false;
      size = avio_rb64(io.get());
      header_size = 16;
    } else if (size == 0) {
      size = left;
    }
    if (size < header_size || size > left) return false;
    has_type |= tag == MKTAG('f', 't', 'y', 'p') && size >= header_size + 8;
    has_movie |= tag == MKTAG('m', 'o', 'o', 'v') && size > header_size;
    has_media |= tag == MKTAG('m', 'd', 'a', 't') && size > header_size;
    pos += static_cast<int64_t>(size);
  }
  return has_type && has_movie && has_media;
}

}  // namespace

extern "C" VEXUMI_API bool vex_probe_media(const char* file_path,
                                           VexMediaInfo* out_info) {
  if (!out_info) return false;
  std::memset(out_info, 0, sizeof(*out_info));
  if (!file_path || file_path[0] == '\0') {
    copy_str(out_info->error_message, sizeof(out_info->error_message),
             "Empty file path");
    return false;
  }

  AVFormatContext* fmt = nullptr;
  int err = avformat_open_input(&fmt, file_path, nullptr, nullptr);
  if (err < 0 || !fmt) {
    char errbuf[AV_ERROR_MAX_STRING_SIZE] = {};
    av_strerror(err, errbuf, sizeof(errbuf));
    copy_str(out_info->error_message, sizeof(out_info->error_message), errbuf);
    return false;
  }

  err = avformat_find_stream_info(fmt, nullptr);
  if (err < 0) {
    char errbuf[AV_ERROR_MAX_STRING_SIZE] = {};
    av_strerror(err, errbuf, sizeof(errbuf));
    copy_str(out_info->error_message, sizeof(out_info->error_message), errbuf);
    avformat_close_input(&fmt);
    return false;
  }

  int v_idx = av_find_best_stream(fmt, AVMEDIA_TYPE_VIDEO, -1, -1, nullptr, 0);
  int a_idx = av_find_best_stream(fmt, AVMEDIA_TYPE_AUDIO, -1, -1, nullptr, 0);

  if (v_idx >= 0) {
    AVStream* vs = fmt->streams[v_idx];
    out_info->has_video = 1;
    out_info->rotation_deg = normalize_rotation_deg(vs);
    int w = vs->codecpar->width;
    int h = vs->codecpar->height;
    if (out_info->rotation_deg == 90 || out_info->rotation_deg == 270) {
      std::swap(w, h);
    }
    out_info->width = w;
    out_info->height = h;

    AVRational rate = av_guess_frame_rate(fmt, vs, nullptr);
    if (rate.num > 0 && rate.den > 0) {
      out_info->fps_num = rate.num;
      out_info->fps_den = rate.den;
    } else {
      out_info->fps_num = 30;
      out_info->fps_den = 1;
    }
    const AVCodecDescriptor* desc = avcodec_descriptor_get(vs->codecpar->codec_id);
    if (desc && desc->name) {
      copy_str(out_info->video_codec, sizeof(out_info->video_codec), desc->name);
    }
  }

  if (a_idx >= 0) {
    AVStream* as = fmt->streams[a_idx];
    out_info->has_audio = 1;
    out_info->audio_sample_rate = as->codecpar->sample_rate;
    out_info->audio_channels = as->codecpar->ch_layout.nb_channels;
    const AVCodecDescriptor* desc = avcodec_descriptor_get(as->codecpar->codec_id);
    if (desc && desc->name) {
      copy_str(out_info->audio_codec, sizeof(out_info->audio_codec), desc->name);
    }
  }

  if (fmt->duration != AV_NOPTS_VALUE && fmt->duration > 0) {
    out_info->duration_us =
        av_rescale_q(fmt->duration, AV_TIME_BASE_Q, AVRational{1, 1000000});
  } else {
    int64_t best_dur = 0;
    for (unsigned i = 0; i < fmt->nb_streams; ++i) {
      AVStream* st = fmt->streams[i];
      if (st->duration != AV_NOPTS_VALUE && st->duration > 0) {
        int64_t d =
            av_rescale_q(st->duration, st->time_base, AVRational{1, 1000000});
        best_dur = std::max(best_dur, d);
      }
    }
    out_info->duration_us = best_dur;
  }

  const bool looks_like_image =
      out_info->has_video && !out_info->has_audio &&
      is_image_format_or_ext(fmt, file_path);

  if (looks_like_image) {
    out_info->media_type = VEX_MEDIA_IMAGE;
    if (out_info->duration_us <= 0 || out_info->duration_us == 40000) {
      out_info->duration_us = 5000000;  // Default 5s for still image
    }
  } else if (out_info->has_video) {
    out_info->media_type = VEX_MEDIA_VIDEO;
  } else if (out_info->has_audio) {
    out_info->media_type = VEX_MEDIA_AUDIO;
  } else {
    out_info->media_type = VEX_MEDIA_UNKNOWN;
  }

  out_info->valid = (out_info->media_type != VEX_MEDIA_UNKNOWN) ? 1 : 0;
  avformat_close_input(&fmt);
  return out_info->valid == 1;
}

extern "C" VEXUMI_API bool vex_probe_publish_media_v1(
    const char* file_path, VexPublishMediaV1* out_info) {
  if (!out_info) return false;
  *out_info = {};
  out_info->container_duration_us = -1;
  out_info->video_duration_us = -1;
  out_info->audio_duration_us = -1;
  auto fail = [out_info](const char* message) {
    copy_str(out_info->error, sizeof(out_info->error), message);
    return false;
  };
  if (!file_path || !*file_path) return fail("Empty file path");
  if (!has_complete_mp4_boxes(file_path)) return fail("Missing, truncated or unsupported MP4 container");

  AVFormatContext* raw = nullptr;
  AVDictionary* options = nullptr;
  av_dict_set(&options, "protocol_whitelist", "file", 0);
  av_dict_set(&options, "enable_drefs", "0", 0);
  const AVInputFormat* mov = av_find_input_format("mov");
  if (!mov) {
    av_dict_free(&options);
    return fail("MP4 demuxer is unavailable");
  }
  const int opened = avformat_open_input(&raw, file_path, mov, &options);
  av_dict_free(&options);
  if (opened < 0) return fail("Unable to open MP4 container");
  auto close = [](AVFormatContext* fmt) { avformat_close_input(&fmt); };
  const std::unique_ptr<AVFormatContext, decltype(close)> fmt(raw, close);
  const auto* brand = av_dict_get(fmt->metadata, "major_brand", nullptr, 0);
  if (!brand || std::strncmp(brand->value, "qt", 2) == 0 ||
      std::strncmp(brand->value, "3g", 2) == 0 ||
      std::strncmp(brand->value, "mj2", 3) == 0) {
    return fail("Unsupported container");
  }
  if (avformat_find_stream_info(fmt.get(), nullptr) < 0) {
    return fail("Unable to read media stream information");
  }
  auto duration = [](const AVStream* stream) -> int64_t {
    return stream->duration < 0
        ? -1
        : av_rescale_q(stream->duration, stream->time_base, AV_TIME_BASE_Q);
  };
  const int vi = av_find_best_stream(fmt.get(), AVMEDIA_TYPE_VIDEO, -1, -1, nullptr, 0);
  const int ai = av_find_best_stream(fmt.get(), AVMEDIA_TYPE_AUDIO, -1, -1, nullptr, 0);
  if (vi < 0 || (fmt->streams[vi]->disposition & AV_DISPOSITION_ATTACHED_PIC)) {
    return fail("No video stream");
  }
  const AVStream* vs = fmt->streams[vi];
  out_info->has_video = 1;
  out_info->width = vs->codecpar->width;
  out_info->height = vs->codecpar->height;
  if (out_info->width <= 0 || out_info->height <= 0) {
    return fail("Invalid video dimensions");
  }
  out_info->video_duration_us = duration(vs);
  auto fps = vs->avg_frame_rate;
  if (fps.num > 0 && fps.den > 0) {
    out_info->fps_num = fps.num;
    out_info->fps_den = fps.den;
  }
  const auto sar = vs->sample_aspect_ratio.num > 0
      ? vs->sample_aspect_ratio : vs->codecpar->sample_aspect_ratio;
  if (sar.num > 0 && sar.den > 0) {
    out_info->sar_num = sar.num;
    out_info->sar_den = sar.den;
  }
  const auto* matrix = av_packet_side_data_get(
      vs->codecpar->coded_side_data, vs->codecpar->nb_coded_side_data,
      AV_PKT_DATA_DISPLAYMATRIX);
  if (matrix && matrix->size >= 9 * sizeof(int32_t)) {
    const auto rotation = av_display_rotation_get(
        reinterpret_cast<const int32_t*>(matrix->data));
    if (std::isfinite(rotation)) {
      out_info->has_rotation = 1;
      out_info->rotation_deg = rotation;
    }
  }
  if (const auto* codec = avcodec_descriptor_get(vs->codecpar->codec_id)) {
    copy_str(out_info->video_codec, sizeof(out_info->video_codec), codec->name);
  }
  if (ai >= 0) {
    const AVStream* as = fmt->streams[ai];
    out_info->has_audio = 1;
    out_info->audio_duration_us = duration(as);
    out_info->audio_sample_rate = as->codecpar->sample_rate;
    out_info->audio_channels = as->codecpar->ch_layout.nb_channels;
    if (const auto* codec = avcodec_descriptor_get(as->codecpar->codec_id)) {
      copy_str(out_info->audio_codec, sizeof(out_info->audio_codec), codec->name);
    }
  }
  if (fmt->duration >= 0) out_info->container_duration_us = fmt->duration;
  copy_str(out_info->container, sizeof(out_info->container), "mp4");

  auto free_packet = [](AVPacket* packet) { av_packet_free(&packet); };
  const std::unique_ptr<AVPacket, decltype(free_packet)> packet(
      av_packet_alloc(), free_packet);
  if (!packet) return fail("Unable to allocate media packet");
  bool has_video_packet = false;
  int result;
  while ((result = av_read_frame(fmt.get(), packet.get())) >= 0) {
    if (packet->flags & AV_PKT_FLAG_CORRUPT) return fail("Corrupted media packet");
    if (packet->stream_index == vi && packet->size > 0) has_video_packet = true;
    av_packet_unref(packet.get());
  }
  if (result != AVERROR_EOF || (fmt->pb && fmt->pb->error) || !has_video_packet) {
    return fail("Unreadable or incomplete MP4");
  }
  return true;
}
