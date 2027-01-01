#include "vexumi_engine.h"

#include "core/audio_mixer.hpp"
#include "core/compositor.hpp"
#include "core/media_decoder.hpp"
#include "core/playback_grid.hpp"
#include "core/prefetch_queue.hpp"
#include "core/seek_coalescer.hpp"
#include "core/surface_ring_policy.hpp"
#include "core/timeline_model.hpp"
#include "keyframe_curve_tests.hpp"
#if defined(_WIN32)
#include "platform/windows/gpu_compositor_d3d11.hpp"
#endif

#include <algorithm>
#include <array>
#include <limits>

#include <atomic>
#include <cassert>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <iostream>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#if defined(_WIN32)
#include <d3d11.h>
#include <dxgi.h>
#include <wrl/client.h>
#pragma comment(lib, "d3d11.lib")
#pragma comment(lib, "dxgi.lib")
#endif

#include <nlohmann/json.hpp>

extern "C" {
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/avutil.h>
#include <libavutil/channel_layout.h>
#include <libavutil/display.h>
#include <libswresample/swresample.h>
#include <libswscale/swscale.h>
}

namespace {

#define CHECK(cond, msg)                                                     \
  do {                                                                       \
    if (!(cond)) {                                                           \
      std::cout.flush();                                                     \
      std::cerr << "TEST FAILED: " << (msg) << " (" << #cond << ")\n"        \
                << std::flush;                                               \
      return 1;                                                              \
    }                                                                        \
  } while (0)

float decoded_audio_peak(const std::string& path) {
  std::array<float, 96> peaks{};
  if (!vex_extract_waveform_peaks(path.c_str(), static_cast<int>(peaks.size()),
                                  peaks.data())) {
    return -1.0f;
  }
  return *std::max_element(peaks.begin(), peaks.end());
}

bool has_synced_streams(const std::string& path) {
  AVFormatContext* format = nullptr;
  if (avformat_open_input(&format, path.c_str(), nullptr, nullptr) < 0) {
    return false;
  }
  bool ok = false;
  if (avformat_find_stream_info(format, nullptr) >= 0) {
    const int audio = av_find_best_stream(format, AVMEDIA_TYPE_AUDIO, -1, -1,
                                          nullptr, 0);
    const int video = av_find_best_stream(format, AVMEDIA_TYPE_VIDEO, -1, -1,
                                          nullptr, 0);
    if (audio >= 0 && video >= 0) {
      const AVStream* a = format->streams[audio];
      const AVStream* v = format->streams[video];
      const double start_delta = a->start_time * av_q2d(a->time_base) -
                                 v->start_time * av_q2d(v->time_base);
      const double duration_delta = a->duration * av_q2d(a->time_base) -
                                    v->duration * av_q2d(v->time_base);
      ok = a->start_time != AV_NOPTS_VALUE && v->start_time != AV_NOPTS_VALUE &&
           std::abs(start_delta) < 0.04 && std::abs(duration_delta) < 0.05;
    }
  }
  avformat_close_input(&format);
  return ok;
}

bool generate_test_mp4(const std::string& path, bool color_regions = false,
                       int rotation_deg = 0) {
  AVFormatContext* fmt = nullptr;
  if (avformat_alloc_output_context2(&fmt, nullptr, "mp4", path.c_str()) < 0) {
    return false;
  }

  const char* enc_names[] = {"h264_mf", "libopenh264", "mpeg4"};
  const AVCodec* vcodec = nullptr;
  AVCodecContext* vctx = nullptr;
  for (const char* n : enc_names) {
    vcodec = avcodec_find_encoder_by_name(n);
    if (!vcodec) continue;
    vctx = avcodec_alloc_context3(vcodec);
    vctx->width = 640;
    vctx->height = 360;
    vctx->time_base = AVRational{1, 30};
    vctx->framerate = AVRational{30, 1};
    vctx->pix_fmt = AV_PIX_FMT_YUV420P;
#if LIBAVCODEC_VERSION_MAJOR >= 61
    const enum AVPixelFormat* fmts = nullptr;
    int cnt = 0;
    if (avcodec_get_supported_config(nullptr, vcodec, AV_CODEC_CONFIG_PIX_FORMAT,
                                     0, reinterpret_cast<const void**>(&fmts),
                                     &cnt) >= 0 &&
        fmts && cnt > 0) {
      vctx->pix_fmt = fmts[0];
      for (int i = 0; i < cnt; ++i) {
        if (fmts[i] == AV_PIX_FMT_YUV420P) {
          vctx->pix_fmt = AV_PIX_FMT_YUV420P;
          break;
        }
      }
    }
#endif
    vctx->bit_rate = 1000000;
    vctx->gop_size = 15;
    if (fmt->oformat->flags & AVFMT_GLOBALHEADER) {
      vctx->flags |= AV_CODEC_FLAG_GLOBAL_HEADER;
    }
    if (avcodec_open2(vctx, vcodec, nullptr) >= 0) break;
    avcodec_free_context(&vctx);
  }
  if (!vctx) {
    avformat_free_context(fmt);
    return false;
  }

  AVStream* vs = avformat_new_stream(fmt, nullptr);
  avcodec_parameters_from_context(vs->codecpar, vctx);
  vs->time_base = vctx->time_base;
  if (rotation_deg != 0) {
    auto* matrix = av_packet_side_data_new(
        &vs->codecpar->coded_side_data, &vs->codecpar->nb_coded_side_data,
        AV_PKT_DATA_DISPLAYMATRIX, 9 * sizeof(int32_t), 0);
    if (!matrix) return false;
    av_display_rotation_set(reinterpret_cast<int32_t*>(matrix->data), rotation_deg);
  }

  const AVCodec* acodec = avcodec_find_encoder_by_name("aac");
  AVCodecContext* actx = avcodec_alloc_context3(acodec);
  actx->sample_rate = 48000;
  av_channel_layout_default(&actx->ch_layout, 2);
  actx->sample_fmt = AV_SAMPLE_FMT_FLTP;
  actx->bit_rate = 128000;
  actx->time_base = AVRational{1, 48000};
  if (fmt->oformat->flags & AVFMT_GLOBALHEADER) {
    actx->flags |= AV_CODEC_FLAG_GLOBAL_HEADER;
  }
  if (avcodec_open2(actx, acodec, nullptr) < 0) {
    avcodec_free_context(&actx);
    avcodec_free_context(&vctx);
    avformat_free_context(fmt);
    return false;
  }
  AVStream* as = avformat_new_stream(fmt, nullptr);
  avcodec_parameters_from_context(as->codecpar, actx);
  as->time_base = actx->time_base;

  if (avio_open(&fmt->pb, path.c_str(), AVIO_FLAG_WRITE) < 0) {
    return false;
  }
  if (avformat_write_header(fmt, nullptr) < 0) return false;

  SwsContext* sws = sws_getContext(640, 360, AV_PIX_FMT_BGRA, 640, 360,
                                   vctx->pix_fmt, SWS_BILINEAR, nullptr,
                                   nullptr, nullptr);
  AVFrame* vf = av_frame_alloc();
  vf->format = vctx->pix_fmt;
  vf->width = 640;
  vf->height = 360;
  av_frame_get_buffer(vf, 32);

  AVFrame* af = av_frame_alloc();
  af->format = actx->sample_fmt;
  av_channel_layout_default(&af->ch_layout, 2);
  af->sample_rate = 48000;
  af->nb_samples = actx->frame_size > 0 ? actx->frame_size : 1024;
  av_frame_get_buffer(af, 0);

  AVPacket* pkt = av_packet_alloc();
  std::vector<uint8_t> bgra(640 * 360 * 4);
  int64_t next_a = 0;

  const int frame_count = color_regions ? 18 : 60;
  for (int i = 0; i < frame_count; ++i) {
    for (int y = 0; y < 360; ++y) {
      for (int x = 0; x < 640; ++x) {
        size_t idx = (static_cast<size_t>(y) * 640 + x) * 4;
        if (color_regions) {
          bgra[idx + 0] = y >= 180 && x < 320 ? 240 : 12;
          bgra[idx + 1] = x >= 320 ? 240 : 12;
          bgra[idx + 2] = (x < 320) == (y < 180) ? 240 : 12;
        } else {
          const bool box = x >= i * 8 && x < i * 8 + 80 && y >= 100 && y < 220;
          bgra[idx + 0] = box ? 40 : 180;   // B
          bgra[idx + 1] = box ? 220 : 60;   // G
          bgra[idx + 2] = box ? 240 : 30;   // R
        }
        bgra[idx + 3] = 255;
      }
    }
    av_frame_make_writable(vf);
    const uint8_t* s[4] = {bgra.data(), nullptr, nullptr, nullptr};
    int ss[4] = {640 * 4, 0, 0, 0};
    sws_scale(sws, s, ss, 0, 360, vf->data, vf->linesize);
    vf->pts = i;
    avcodec_send_frame(vctx, vf);
    while (avcodec_receive_packet(vctx, pkt) == 0) {
      av_packet_rescale_ts(pkt, vctx->time_base, vs->time_base);
      pkt->stream_index = vs->index;
      av_interleaved_write_frame(fmt, pkt);
      av_packet_unref(pkt);
    }

    int64_t target_a = ((i + 1) * 48000LL) / 30;
    while (next_a < target_a) {
      av_frame_make_writable(af);
      float* ch0 = reinterpret_cast<float*>(af->data[0]);
      float* ch1 = reinterpret_cast<float*>(af->data[1]);
      for (int k = 0; k < af->nb_samples; ++k) {
        double t = static_cast<double>(next_a + k) / 48000.0;
        float val = static_cast<float>(0.35 * std::sin(2.0 * 3.14159265 * 440.0 * t));
        ch0[k] = val;
        ch1[k] = val;
      }
      af->pts = next_a;
      avcodec_send_frame(actx, af);
      while (avcodec_receive_packet(actx, pkt) == 0) {
        av_packet_rescale_ts(pkt, actx->time_base, as->time_base);
        pkt->stream_index = as->index;
        av_interleaved_write_frame(fmt, pkt);
        av_packet_unref(pkt);
      }
      next_a += af->nb_samples;
    }
  }

  avcodec_send_frame(vctx, nullptr);
  while (avcodec_receive_packet(vctx, pkt) == 0) {
    av_packet_rescale_ts(pkt, vctx->time_base, vs->time_base);
    pkt->stream_index = vs->index;
    av_interleaved_write_frame(fmt, pkt);
    av_packet_unref(pkt);
  }
  avcodec_send_frame(actx, nullptr);
  while (avcodec_receive_packet(actx, pkt) == 0) {
    av_packet_rescale_ts(pkt, actx->time_base, as->time_base);
    pkt->stream_index = as->index;
    av_interleaved_write_frame(fmt, pkt);
    av_packet_unref(pkt);
  }

  av_write_trailer(fmt);
  av_packet_free(&pkt);
  av_frame_free(&af);
  av_frame_free(&vf);
  sws_freeContext(sws);
  avcodec_free_context(&actx);
  avcodec_free_context(&vctx);
  avio_closep(&fmt->pb);
  avformat_free_context(fmt);
  return true;
}

int count_non_black_pixels(const uint8_t* bgra, size_t byte_len) {
  if (!bgra) return 0;
  int non_black = 0;
  for (size_t i = 0; i + 3 < byte_len; i += 4) {
    if (bgra[i] > 10 || bgra[i + 1] > 10 || bgra[i + 2] > 10) {
      non_black++;
    }
  }
  return non_black;
}

double compute_orange_box_x_centroid(const uint8_t* bgra,
                                     int32_t width,
                                     int32_t height) {
  if (!bgra || width <= 0 || height <= 0) return -1.0;
  double sum_x = 0.0;
  int count = 0;
  for (int32_t y = 80; y < std::min(height, 240); ++y) {
    for (int32_t x = 0; x < width; ++x) {
      const size_t idx = (static_cast<size_t>(y) * width + x) * 4;
      const uint8_t b = bgra[idx + 0];
      const uint8_t g = bgra[idx + 1];
      const uint8_t r = bgra[idx + 2];
      // Orange box in synthetic video has R~240, G~220, B~40 vs background B~180, G~60, R~30
      if (r > 160 && g > 140 && b < 110) {
        sum_x += x;
        count++;
      }
    }
  }
  return count > 50 ? (sum_x / count) : -1.0;
}

#if defined(_WIN32)
bool readback_shared_d3d11_texture_non_black(HANDLE shared_handle,
                                             int32_t expected_w,
                                             int32_t expected_h,
                                             int* out_non_black,
                                             std::vector<uint8_t>* pixels = nullptr) {
  if (!shared_handle || !out_non_black) return false;
  *out_non_black = 0;
  using Microsoft::WRL::ComPtr;
  ComPtr<ID3D11Device> dev;
  ComPtr<ID3D11DeviceContext> ctx;
  D3D_FEATURE_LEVEL levels[] = {D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0};
  D3D_FEATURE_LEVEL out_lvl{};
  if (FAILED(D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr,
                               D3D11_CREATE_DEVICE_BGRA_SUPPORT, levels, 2,
                               D3D11_SDK_VERSION, &dev, &out_lvl, &ctx))) {
    return false;
  }
  ComPtr<ID3D11Texture2D> shared_tex;
  if (FAILED(dev->OpenSharedResource(shared_handle,
                                     __uuidof(ID3D11Texture2D),
                                     reinterpret_cast<void**>(shared_tex.GetAddressOf())))) {
    return false;
  }
  D3D11_TEXTURE2D_DESC desc{};
  shared_tex->GetDesc(&desc);
  if (static_cast<int32_t>(desc.Width) != expected_w ||
      static_cast<int32_t>(desc.Height) != expected_h) {
    return false;
  }
  D3D11_TEXTURE2D_DESC st_desc = desc;
  st_desc.Usage = D3D11_USAGE_STAGING;
  st_desc.BindFlags = 0;
  st_desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
  st_desc.MiscFlags = 0;
  ComPtr<ID3D11Texture2D> staging;
  if (FAILED(dev->CreateTexture2D(&st_desc, nullptr, &staging))) {
    return false;
  }
  ctx->CopyResource(staging.Get(), shared_tex.Get());
  D3D11_MAPPED_SUBRESOURCE mapped{};
  if (FAILED(ctx->Map(staging.Get(), 0, D3D11_MAP_READ, 0, &mapped))) {
    return false;
  }
  int non_black = 0;
  const size_t row_bytes = static_cast<size_t>(expected_w) * 4;
  if (pixels) pixels->resize(row_bytes * expected_h);
  for (int32_t y = 0; y < expected_h; ++y) {
    const uint8_t* row =
        static_cast<const uint8_t*>(mapped.pData) + y * mapped.RowPitch;
    non_black += count_non_black_pixels(row, row_bytes);
    if (pixels) std::memcpy(pixels->data() + row_bytes * y, row, row_bytes);
  }
  ctx->Unmap(staging.Get(), 0);
  *out_non_black = non_black;
  return true;
}
#endif

nlohmann::json vertical_timeline(const std::string& source) {
  using json = nlohmann::json;
  json main = {
      {"id", "main"}, {"trackId", "game"}, {"kind", "video"}, {"sourcePath", source},
      {"sourceInUs", 100000}, {"durationUs", 400000},
      {"crop", {{"right", 0.5}, {"bottom", 0.5}}},
      {"placement", {{"y", 0.22}, {"height", 0.52}, {"fill", true}}},
  };
  json camera = main;
  camera["id"] = "camera";
  camera["trackId"] = "webcam";
  camera["videoOnly"] = true;
  camera["crop"] = {{"left", 0.5}, {"bottom", 0.5}};
  camera["placement"] = {
      {"x", 0.55}, {"y", 0.04}, {"width", 0.40}, {"height", 0.15}, {"fill", true},
  };
  json background = main;
  background["id"] = "blur";
  background["trackId"] = "back";
  background["videoOnly"] = true;
  background["crop"] = json::object();
  background["placement"] = {{"fill", true}};
  background["effects"] = {{"blurRadius", 30.0}};
  return {
      {"width", 180}, {"height", 320}, {"fpsNum", 30}, {"fpsDen", 1},
      {"backgroundArgb", uint32_t{0xFF223344}}, {"masterGain", 0.5},
      {"tracks",
       {{{"id", "back"}, {"order", -1}}, {{"id", "game"}, {"order", 0}},
        {{"id", "webcam"}, {"order", 1}}}},
      {"clips", json::array({background, main, camera})},
  };
}

const uint8_t* pixel_at(const std::vector<uint8_t>& pixels, int width,
                        int height, double x, double y) {
  return pixels.data() + (static_cast<int>(y * height) * width +
                          static_cast<int>(x * width)) * 4;
}

bool has_vertical_regions(const std::vector<uint8_t>& pixels, int width, int height) {
  const auto* main = pixel_at(pixels, width, height, 0.5, 0.48);
  const auto* webcam = pixel_at(pixels, width, height, 0.75, 0.11);
  return main[2] > 200 && main[1] < 50 && main[0] < 50 &&
         webcam[1] > 200 && webcam[2] < 50 && webcam[0] < 50;
}

int check_vertical_exports(VexEngine* engine, nlohmann::json timeline,
                           const std::filesystem::path& directory,
                           const std::string& source) {
  constexpr std::array sizes{std::pair{1080, 1920}, std::pair{1080, 1080},
                             std::pair{1080, 1350}, std::pair{1920, 1080}};
  const float reference = decoded_audio_peak(source);
  CHECK(reference > 0.1f, "vertical source contains measurable audio");
  vex_engine_set_audio_gain(engine, 0.0f, true);
  for (const auto& [width, height] : sizes) {
    const auto path = (directory / ("vertical-" + std::to_string(width) + "x" +
                                   std::to_string(height) + ".mp4")).string();
    timeline["width"] = width;
    timeline["height"] = height;
    const nlohmann::json spec = {
        {"outputPath", path}, {"width", width}, {"height", height},
        {"fpsNum", 30}, {"fpsDen", 1}, {"videoBitrateKbps", 8000},
        {"audioBitrateKbps", 192}, {"timeline", timeline},
    };
    VexExportJob* job = vex_export_start(engine, spec.dump().c_str());
    CHECK(job, "start vertical MP4 export");
    VexExportStatus status{};
    for (int attempt = 0; attempt < 600; ++attempt) {
      vex_export_poll(job, &status);
      if (status.state >= 2) break;
      std::this_thread::sleep_for(std::chrono::milliseconds(50));
    }
    vex_export_destroy(job);
    CHECK(status.state == 2, "vertical MP4 export completes");
    VexMediaInfo info{};
    CHECK(vex_probe_media(path.c_str(), &info) && info.width == width &&
          info.height == height && info.fps_num == 30 * info.fps_den &&
          info.duration_us >= 380000 && info.duration_us <= 450000,
          "vertical export preserves dimensions, FPS and selected duration");
    CHECK(has_synced_streams(path), "vertical export A/V stream timestamps agree");
    const float ratio = decoded_audio_peak(path) / reference;
    CHECK(std::abs(ratio - 0.5f) < 0.10f,
          "vertical layers do not duplicate audio and honor project master");

    auto decode = timeline;
    decode["clips"] = nlohmann::json::array({
        {{"id", "result"}, {"trackId", "game"}, {"sourcePath", path},
         {"durationUs", 400000}},
    });
    CHECK(vex_engine_sync_timeline_json(engine, decode.dump().c_str()),
          "open the real exported MP4 for pixel validation");
    std::vector<uint8_t> decoded(static_cast<size_t>(width) * height * 4);
    CHECK(vex_engine_render_frame_bgra(engine, 150000, width, height, decoded.data()) &&
          has_vertical_regions(decoded, width, height),
          "decoded MP4 contains the expected main and camera pixels");
    std::cout << "Vertical MP4 " << width << "x" << height
              << " 30 fps, audio ratio " << ratio << ": " << path << "\n";
  }
  return 0;
}

}  // namespace

int main() {
  std::cout << std::unitbuf;
  namespace fs = std::filesystem;
  if (run_keyframe_curve_tests() != 0) return 1;

  // Deterministic unit tests for GPU surface ring ownership (9.6.7.1)
  {
    using vexumi::SurfaceSlotState;
    using vexumi::select_back_surface_slot;

    // 1. Initial frame before any valid frame picks slot 0.
    SurfaceSlotState slots[4]{};
    CHECK(select_back_surface_slot(slots, 4, false, 0, -1) == 0,
          "initial back target selects slot 0");

    // 2. After publishing slot 0 and Flutter acquiring + immediately releasing
    //    (active_readers == 0, last_acquired == 0), rapid renders must never
    //    overwrite front OR last_acquired.
    uint64_t seq = 1;
    slots[0].last_used_seq = seq++;
    int front = 0;
    int last_acquired = 0;
    slots[0].last_used_seq = seq++;  // acquire bump, active_readers stays 0
    for (int iter = 0; iter < 50; ++iter) {
      const int back =
          select_back_surface_slot(slots, 4, true, front, last_acquired);
      CHECK(back >= 0 && back < 4, "back slot in range");
      CHECK(back != front, "back slot never overwrites front");
      CHECK(back != last_acquired,
            "back slot never overwrites last_acquired even with 0 active_readers");
      slots[back].last_used_seq = seq++;
      front = back;
    }

    // 3. Simultaneous active reader + last_acquired + front leaves 4th slot.
    SurfaceSlotState busy[4] = {
        {1, 10},  // slot 0: active reader held
        {0, 20},  // slot 1: last_acquired (released immediately)
        {0, 30},  // slot 2: current front
        {0, 25},  // slot 3: free
    };
    CHECK(select_back_surface_slot(busy, 4, true, 2, 1) == 3,
          "4th slot chosen when front, last_acquired, and active_reader occupy 3");

    // 4. LRU avoids recently acquired previous slot when Flutter advances.
    SurfaceSlotState lru[4] = {
        {0, 50},  // slot 0: acquired just before current front
        {0, 52},  // slot 1: current front & last_acquired
        {0, 10},  // slot 2: oldest unused
        {0, 15},  // slot 3: older unused
    };
    CHECK(select_back_surface_slot(lru, 4, true, 1, 1) == 2,
          "LRU picks least recently used slot");

    // 5. Fallback still protects front when all non-front slots have active readers.
    SurfaceSlotState all_readers[4] = {
        {1, 12},
        {0, 40},  // front
        {1, 8},   // oldest reader
        {1, 15},
    };
    CHECK(select_back_surface_slot(all_readers, 4, true, 1, 0) == 2,
          "fallback still protects front and chooses oldest non-front slot");
    std::cout << "Surface ring ownership unit tests: PASS\n";
  }
  const fs::path tmp_dir = fs::temp_directory_path() / "vexumi_tests";
  fs::create_directories(tmp_dir);
  const std::string src_mp4 = (tmp_dir / "input_fixture.mp4").string();
  const std::string proxy_mp4 = (tmp_dir / "proxy_fixture.mp4").string();
  const std::string thumb_png = (tmp_dir / "thumb.png").string();
  const std::string out_mp4 = (tmp_dir / "exported.mp4").string();
  std::remove(src_mp4.c_str());
  std::remove(proxy_mp4.c_str());
  std::remove(thumb_png.c_str());
  std::remove(out_mp4.c_str());

  char enc_buf[256] = {};
  vex_get_available_h264_encoders(enc_buf, sizeof(enc_buf));
  std::cout << "Available H264 encoders: " << enc_buf << "\n";

  CHECK(generate_test_mp4(src_mp4), "generate synthetic test MP4");
  const auto regions_path = (tmp_dir / "vertical-regions.mp4").string();
  const auto rotated_path = (tmp_dir / "vertical-regions-rotated.mp4").string();
  CHECK(generate_test_mp4(regions_path, true), "generate four-color vertical source");
  CHECK(generate_test_mp4(rotated_path, true, 90), "generate rotated source");
  const auto vertical = vertical_timeline(regions_path);

  VexMediaInfo info{};
  CHECK(vex_probe_media(src_mp4.c_str(), &info), "probe generated MP4");
  CHECK(info.valid == 1, "media info valid");
  CHECK(info.media_type == VEX_MEDIA_VIDEO, "media type video");
  CHECK(info.width == 640 && info.height == 360, "dimensions 640x360");
  CHECK(info.has_audio == 1, "has audio");
  CHECK(info.duration_us >= 1800000 && info.duration_us <= 2300000, "duration ~2s");

  VexPublishMediaV1 publish{};
  CHECK(vex_probe_publish_media_v1(src_mp4.c_str(), &publish),
        "versioned publication probe reads the real MP4");
  CHECK(std::strcmp(publish.container, "mp4") == 0 && publish.has_video &&
            publish.has_audio && publish.width == 640 && publish.height == 360,
        "publication probe measures the coded dimensions and both streams");
  CHECK(publish.fps_den > 0 && av_q2d({publish.fps_num, publish.fps_den}) > 29 &&
            av_q2d({publish.fps_num, publish.fps_den}) < 31 &&
            publish.video_duration_us > 0 && publish.audio_duration_us > 0 &&
            publish.container_duration_us >= publish.video_duration_us &&
            publish.video_codec[0] && std::strcmp(publish.audio_codec, "aac") == 0 &&
            publish.audio_sample_rate > 0 && publish.audio_channels > 0,
        "publication probe measures codec, FPS, durations and audio parameters");
  CHECK(vex_probe_publish_media_v1(rotated_path.c_str(), &publish) &&
            publish.has_rotation && std::abs(std::abs(publish.rotation_deg) - 90) < 0.01 &&
            publish.width == 640 && publish.height == 360,
        "publication probe reports rotation separately from coded dimensions");
  CHECK(!vex_probe_publish_media_v1("", &publish) && !publish.has_video && publish.error[0],
        "publication probe rejects empty paths without stale measurements");

  CHECK(vex_extract_thumbnail_png(src_mp4.c_str(), 500000, 160, 90,
                                  thumb_png.c_str()),
        "extract thumbnail PNG");
  CHECK(fs::exists(thumb_png) && fs::file_size(thumb_png) > 100,
        "thumbnail file non-empty");

  std::vector<float> peaks(64, 0.0f);
  CHECK(vex_extract_waveform_peaks(src_mp4.c_str(), 64, peaks.data()),
        "extract waveform peaks");
  float max_peak = 0.0f;
  for (float p : peaks) max_peak = std::max(max_peak, p);
  CHECK(max_peak > 0.1f, "waveform detected audio energy");

  std::vector<float> scene_scores(24, 0.0f);
  const int32_t scene_count = vex_analyze_scene_changes(
      src_mp4.c_str(), 24, scene_scores.data(), 24);
  CHECK(scene_count > 0, "frame-based scene analysis produced scores");
  float max_scene = 0.0f;
  for (int i = 0; i < scene_count; ++i) {
    CHECK(scene_scores[i] >= 0.0f && scene_scores[i] <= 1.0f,
          "scene score normalized");
    max_scene = std::max(max_scene, scene_scores[i]);
  }
  CHECK(max_scene > 0.02f, "moving fixture produces visual change");

  CHECK(vex_generate_proxy_mp4(src_mp4.c_str(), proxy_mp4.c_str(), 180),
        "generate proxy MP4 downscaled to 180p");
  VexMediaInfo proxy_info{};
  CHECK(vex_probe_media(proxy_mp4.c_str(), &proxy_info), "probe proxy MP4");
  CHECK(proxy_info.valid == 1 && proxy_info.height == 180 && proxy_info.width == 320,
        "proxy MP4 scaled to 320x180");

  VexEngine* eng = vex_engine_create(640, 360, 128);
  CHECK(eng != nullptr, "create engine");

  nlohmann::json tl = {
      {"width", 640},
      {"height", 360},
      {"fpsNum", 30},
      {"fpsDen", 1},
      {"tracks",
       {
           {{"id", "v1"}, {"kind", "video"}, {"order", 0}, {"muted", false}, {"hidden", false}, {"volume", 1.0}},
           {{"id", "t1"}, {"kind", "text"}, {"order", 1}, {"muted", false}, {"hidden", false}, {"volume", 1.0}},
       }},
      {"clips",
       {
           {
               {"id", "c1"},
               {"trackId", "v1"},
               {"kind", "video"},
               {"sourcePath", src_mp4},
               {"audioSourcePath", src_mp4},
               {"timelineStartUs", 0},
               {"durationUs", 1200000},
               {"sourceInUs", 200000},
               {"speed", 1.0},
               {"volume", 0.8},
               {"fadeInUs", 100000},
               {"fadeOutUs", 100000},
               {"effects", {{"brightness", 0.05}, {"contrast", 1.1}, {"saturation", 1.0}, {"blurRadius", 2.0}}},
               {"transitionIn", {{"kind", "cross_dissolve"}, {"durationUs", 200000}}},
               {"transitionOut", {{"kind", "fade_black"}, {"durationUs", 200000}}},
           },
           {
               {"id", "txt1"},
               {"trackId", "t1"},
               {"kind", "text"},
               {"timelineStartUs", 100000},
               {"durationUs", 900000},
               {"text", {{"content", "VEXUMI TEST"}, {"fontSize", 64.0}, {"colorArgb", 0xFFFFFFFF}, {"strokeEnabled", true}, {"strokeColorArgb", 0xFF000000}, {"strokeWidth", 2.0}, {"shadowEnabled", true}, {"animation", "wordHighlight"}, {"highlightColorArgb", 0xFF00C2FF}, {"wordTimings", {{{"word", "VEXUMI"}, {"startOffsetUs", 0}, {"endOffsetUs", 500000}}, {{"word", "TEST"}, {"startOffsetUs", 500000}, {"endOffsetUs", 900000}}}}}},
           },
       }},
  };
  const std::string tl_str = tl.dump();
  CHECK(vex_engine_sync_timeline_json(eng, tl_str.c_str()), "sync timeline");

  std::vector<uint8_t> frame(640 * 360 * 4, 0);
  CHECK(vex_engine_render_frame_bgra(eng, 500000, 640, 360, frame.data()),
        "render frame at 0.5s");
  int non_black = 0;
  for (size_t i = 0; i < frame.size(); i += 4) {
    if (frame[i] > 10 || frame[i + 1] > 10 || frame[i + 2] > 10) non_black++;
  }
  CHECK(non_black > 50000, "rendered frame contains visible pixels");

  // Text stroke + word-highlight rendering: the active word changes over time,
  // so frames rendered at two word timings must differ.
  {
    nlohmann::json text_tl = {
        {"width", 640},
        {"height", 360},
        {"fpsNum", 30},
        {"fpsDen", 1},
        {"tracks", {{{"id", "t1"}, {"kind", "text"}, {"order", 0}}}},
        {"clips",
         {{{"id", "txt"},
           {"trackId", "t1"},
           {"kind", "text"},
           {"timelineStartUs", 0},
           {"durationUs", 2000000},
           {"text",
            {{"content", "VEXUMI TEST"},
             {"fontSize", 64.0},
             {"colorArgb", 0xFFFFFFFF},
             {"strokeEnabled", true},
             {"strokeColorArgb", 0xFF000000},
             {"strokeWidth", 3.0},
             {"animation", "wordHighlight"},
             {"highlightColorArgb", 0xFF00C2FF},
             {"wordTimings",
              {{{"word", "VEXUMI"},
                {"startOffsetUs", 0},
                {"endOffsetUs", 600000}},
               {{"word", "TEST"},
                {"startOffsetUs", 600000},
                {"endOffsetUs", 1200000}}}}}}}}},
    };
    CHECK(vex_engine_sync_timeline_json(eng, text_tl.dump().c_str()),
          "sync text-only timeline");
    std::vector<uint8_t> word_a(640 * 360 * 4, 0);
    std::vector<uint8_t> word_b(640 * 360 * 4, 0);
    CHECK(vex_engine_render_frame_bgra(eng, 300000, 640, 360, word_a.data()),
          "render first highlighted word");
    CHECK(vex_engine_render_frame_bgra(eng, 900000, 640, 360, word_b.data()),
          "render second highlighted word");
    size_t diff = 0;
    for (size_t i = 0; i < word_a.size(); ++i) {
      if (word_a[i] != word_b[i]) ++diff;
    }
    CHECK(diff > 1000, "word highlight changes the rendered text");
    CHECK(vex_engine_sync_timeline_json(eng, tl_str.c_str()),
          "restore main timeline");
  }

  nlohmann::json exp_spec = {
      {"outputPath", out_mp4},
      {"width", 640},
      {"height", 360},
      {"fpsNum", 30},
      {"fpsDen", 1},
      {"videoBitrateKbps", 1500},
      {"audioBitrateKbps", 128},
      {"preferredEncoder", "auto"},
      {"timeline", tl},
  };
  VexExportJob* job = vex_export_start(eng, exp_spec.dump().c_str());
  CHECK(job != nullptr, "start export job");

  VexExportStatus st{};
  for (int iter = 0; iter < 300; ++iter) {
    vex_export_poll(job, &st);
    if (st.state >= 2) break;
    std::this_thread::sleep_for(std::chrono::milliseconds(50));
  }
  std::cout << "Export state=" << st.state << " encoder=" << st.selected_encoder
            << " frames=" << st.current_frame << "/" << st.total_frames
            << " elapsedMs=" << st.elapsed_ms << " err=" << st.error_message << "\n";
  CHECK(st.state == 2, "export completed cleanly");
  vex_export_destroy(job);

  VexMediaInfo out_info{};
  CHECK(vex_probe_media(out_mp4.c_str(), &out_info), "probe exported MP4");
  CHECK(out_info.valid == 1 && out_info.has_video == 1 && out_info.has_audio == 1,
        "exported MP4 has valid video and audio");
  CHECK(out_info.width == 640 && out_info.height == 360, "exported MP4 dimensions");
  CHECK(out_info.duration_us >= 1000000 && out_info.duration_us <= 1400000,
        "exported MP4 matches trimmed duration ~1.2s");

  const float full_peak = decoded_audio_peak(out_mp4);
  CHECK(full_peak > 0.05f, "full-volume MP4 contains a real audio signal");
  CHECK(has_synced_streams(out_mp4), "full-volume MP4 timing");
  vex_engine_set_audio_gain(eng, 0.0f, true);
  for (const float gain : {0.0f, 0.25f, 0.5f, 1.0f}) {
    const std::string path =
        (tmp_dir / ("master-" + std::to_string(gain) + ".mp4")).string();
    auto spec = exp_spec;
    spec["outputPath"] = path;
    spec["timeline"]["masterGain"] = gain;
    VexExportJob* gain_job = vex_export_start(eng, spec.dump().c_str());
    CHECK(gain_job != nullptr, "start MP4 master volume export");
    VexExportStatus gain_status{};
    for (int iteration = 0; iteration < 300; ++iteration) {
      vex_export_poll(gain_job, &gain_status);
      if (gain_status.state >= 2) break;
      std::this_thread::sleep_for(std::chrono::milliseconds(50));
    }
    vex_export_destroy(gain_job);
    CHECK(gain_status.state == 2, "master volume MP4 completes");
    const float peak = decoded_audio_peak(path);
    const float ratio = peak / full_peak;
    std::cout << "Master MP4 gain " << gain << ": decoded peak " << peak
              << ", full-volume ratio " << ratio << "\n";
    CHECK(peak >= 0.0f && std::abs(ratio - gain) < (gain == 0 ? 0.001f : 0.08f),
          "decoded MP4 amplitude follows project master with muted monitor");
    CHECK(has_synced_streams(path), "master volume preserves MP4 A/V sync");
  }

  {
    using vexumi::AudioMixer;
    vexumi::TimelineSnapshot snapshot;
    std::string parse_error;
    CHECK(vexumi::TimelineSnapshot::parse_from_json(tl_str, snapshot, parse_error),
          "playback test timeline parses");
    constexpr int frames = 512;
    std::array<float, frames * AudioMixer::kChannels> samples{};
    std::array<float, frames * AudioMixer::kChannels> reference{};
    vexumi::MediaDecoderPool pool;
    AudioMixer mixer;
    const auto mix = [&](int64_t start, float master, float monitor, auto& out) {
      snapshot.master_gain = master;
      return mixer.mix_block(snapshot, start, frames, pool, out.data(),
                             monitor, true);
    };
    CHECK(mix(280000, 1.0f, 1.0f, reference), "playback mixer reads PCM");
    for (float gain : {0.25f, 0.5f, 1.0f, 0.0f}) {
      mixer.reset_gain();
      CHECK(mix(280000, gain, 1.0f, samples), "playback master gain PCM");
      for (size_t i = 0; i < samples.size(); ++i) {
        CHECK(std::isfinite(samples[i]) &&
              std::abs(samples[i] - reference[i] * gain) < 0.001f,
              "playback PCM amplitude follows master gain");
      }
    }
    mixer.reset_gain();
    CHECK(mix(280000, 0.5f, 0.5f, samples), "preview monitor PCM");
    for (size_t i = 0; i < samples.size(); ++i) {
      CHECK(std::abs(samples[i] - reference[i] * 0.25f) < 0.001f,
            "preview monitor multiplies playback master gain");
    }

    mixer.reset_gain();
    CHECK(mix(280000, 1.0f, 1.0f, samples), "initialize playback gain");
    CHECK(mix(280000, 0.0f, 1.0f, samples), "mute ramps through PCM");
    float early_energy = 0.0f;
    for (int frame = 0; frame < frames; ++frame) {
      const float gain = std::max(0.0f, 1.0f - (frame + 1) / 240.0f);
      for (int ch = 0; ch < AudioMixer::kChannels; ++ch) {
        const size_t i = frame * AudioMixer::kChannels + ch;
        early_energy += std::abs(samples[i]);
        CHECK(std::abs(samples[i] - reference[i] * gain) < 0.001f,
              "mute reaches zero on its sample ramp");
      }
    }
    CHECK(early_energy > 0.1f, "mute does not jump directly to silence");
    CHECK(mix(280000, 1.0f, 1.0f, samples), "unmute ramps through PCM");
    CHECK(std::abs(samples.back() - reference.back()) < 0.001f,
          "unmute reaches full gain");
    mixer.reset_gain();
    CHECK(mix(280000, std::numeric_limits<float>::quiet_NaN(), 1.0f, samples),
          "nonfinite gain still consumes audio");
    CHECK(std::all_of(samples.begin(), samples.end(),
                      [](float sample) { return sample == 0.0f; }),
          "nonfinite gain produces finite silence");
  }
  vex_engine_set_audio_gain(eng, 1.0f, true);

  // Verify fade_black at clip tail (t = 1.19s -> near black)
  std::vector<uint8_t> tail_frame(640 * 360 * 4, 255);
  CHECK(vex_engine_render_frame_bgra(eng, 1190000, 640, 360, tail_frame.data()),
        "render fade_black tail frame");
  uint64_t luma_sum = 0;
  for (size_t i = 0; i < tail_frame.size(); i += 4) {
    luma_sum += tail_frame[i] + tail_frame[i + 1] + tail_frame[i + 2];
  }
  double avg_channel = static_cast<double>(luma_sum) / (640.0 * 360.0 * 3.0);
  CHECK(avg_channel < 40.0, "fade_black darkened tail frame");

  {
    constexpr int width = 180;
    constexpr int height = 320;
    std::vector<uint8_t> pixels(width * height * 4);
    CHECK(vex_engine_sync_timeline_json(eng, vertical.dump().c_str()) &&
          vex_engine_render_frame_bgra(eng, 150000, width, height, pixels.data()) &&
          has_vertical_regions(pixels, width, height),
          "CPU compositor renders separate source crops at their destinations");
    const auto* blend = pixel_at(pixels, width, height, 0.497, 0.87);
    CHECK(blend[0] > 50 && blend[2] > 50, "background contains real blurred pixels");

    const double moved_camera[] = {0.5, 0, 0, 0.5, 0.05, 0.76, 0.4, 0.15};
    CHECK(vex_engine_preview_clip_geometry(eng, "camera", moved_camera) &&
          vex_engine_render_frame_bgra(eng, 150000, width, height, pixels.data()),
          "transient geometry updates the active native composition");
    const auto* moved = pixel_at(pixels, width, height, 0.25, 0.83);
    CHECK(moved[1] > 200 && moved[2] < 50 && moved[0] < 50,
          "camera moves independently of the main image");

    auto fit = vertical;
    fit["clips"].erase(0);
    fit["clips"][0]["placement"]["fill"] = false;
    CHECK(vex_engine_sync_timeline_json(eng, fit.dump().c_str()) &&
          vex_engine_render_frame_bgra(eng, 150000, width, height, pixels.data()),
          "render aspect-fit and solid backdrop");
    const auto* letterbox = pixel_at(pixels, width, height, 0.5, 0.24);
    CHECK(letterbox[0] == 0x44 && letterbox[1] == 0x33 && letterbox[2] == 0x22,
          "fit preserves aspect inside its placement and uses project background");

    VexMediaInfo rotated_info{};
    CHECK(vex_probe_media(rotated_path.c_str(), &rotated_info) &&
          rotated_info.width == 360 && rotated_info.height == 640 &&
          rotated_info.rotation_deg == 90, "video probe returns the oriented frame size");
    auto rotated = vertical;
    auto rotated_main = rotated["clips"][1];
    rotated_main["sourcePath"] = rotated_path;
    rotated_main["placement"] = {{"fill", true}};
    rotated["clips"] = nlohmann::json::array({rotated_main});
    CHECK(vex_engine_sync_timeline_json(eng, rotated.dump().c_str()) &&
          vex_engine_render_frame_bgra(eng, 150000, width, height, pixels.data()),
          "render crop against the oriented source frame");
    const auto* rotated_crop = pixel_at(pixels, width, height, 0.5, 0.5);
    CHECK(rotated_crop[0] > 200 && rotated_crop[1] < 50 && rotated_crop[2] < 50,
          "crop reads the original blue quadrant after clockwise rotation");

    CHECK(check_vertical_exports(eng, vertical, tmp_dir, regions_path) == 0,
          "four real vertical studio exports passed");
  }
  vex_engine_destroy(eng);

#if defined(_WIN32)
  // Verify live D3D11 GPU compositor, shared DXGI handles, playback clock & WASAPI path
  {
    struct MockGpuHost {
      VexEngineObtainGpuFrameFn cb = nullptr;
      void* ud = nullptr;
      std::atomic<int> notified{0};
      std::atomic<bool> unregistered{false};
    } host;

    VexHostTextureCallbacks cbs{};
    cbs.host_context = &host;
    cbs.register_gpu_texture = [](void* ctx, VexEngineObtainGpuFrameFn cb,
                                  void* ud) -> int64_t {
      auto* h = static_cast<MockGpuHost*>(ctx);
      h->cb = cb;
      h->ud = ud;
      return 42;
    };
    cbs.unregister_texture = [](void* ctx, int64_t tid) {
      if (tid == 42) static_cast<MockGpuHost*>(ctx)->unregistered.store(true);
    };
    cbs.mark_frame_available = [](void* ctx, int64_t tid) -> bool {
      if (tid == 42) {
        static_cast<MockGpuHost*>(ctx)->notified.fetch_add(1);
        return true;
      }
      return false;
    };

    vex_set_global_texture_host(&cbs);
    VexEngine* gpu_eng = vex_engine_create(640, 360, 64);
    CHECK(gpu_eng != nullptr, "create GPU-backed engine");
    CHECK(vex_engine_get_texture_id(gpu_eng) == 42, "GPU texture id registered");
    CHECK(vex_engine_sync_timeline_json(gpu_eng, tl_str.c_str()),
          "sync timeline on GPU engine");
    vex_engine_seek_us(gpu_eng, 500000);

    for (int i = 0; i < 60 && host.notified.load() < 2; ++i) {
      std::this_thread::sleep_for(std::chrono::milliseconds(25));
    }

    VexPlaybackState pst{};
    vex_engine_get_playback_state(gpu_eng, &pst);
    std::cout << "GPU state: gpu=" << pst.gpu_accelerated
              << " hwDecode=" << pst.hw_decode_active
              << " frames=" << pst.frames_rendered
              << " compositeUs=" << pst.last_composite_us << "\n";
    CHECK(pst.gpu_accelerated == 1, "D3D11 GPU compositor active");
    CHECK(pst.frames_rendered >= 1 && host.cb != nullptr,
          "GPU render loop produced frames");
    CHECK(pst.seek_requests >= 1, "seek request counter populated");
    CHECK(pst.seek_completed >= 1, "seek completion counter populated");
    CHECK(pst.stale_frames_dropped >= 0, "stale frame counter available");

    const VexGpuFrame* gframe = host.cb(640, 360, host.ud);
    CHECK(gframe != nullptr && gframe->handle != nullptr,
          "acquired valid DXGI shared handle");
    CHECK(gframe->width == 640 && gframe->height == 360,
          "GPU surface matches requested size");
    if (gframe->release_cb) gframe->release_cb(gframe->release_ctx);

    // Resize & play briefly + step frame
    const int before_resize = host.notified.load();
    vex_engine_set_preview_size(gpu_eng, 320, 180);
    for (int i = 0; i < 40 && host.notified.load() <= before_resize; ++i) {
      std::this_thread::sleep_for(std::chrono::milliseconds(20));
    }
    const VexGpuFrame* rframe = host.cb(320, 180, host.ud);
    CHECK(rframe != nullptr && rframe->handle != nullptr &&
              rframe->width == 320 && rframe->height == 180,
          "resized D3D11 GPU surface to 320x180");
    if (rframe->release_cb) rframe->release_cb(rframe->release_ctx);

    vex_engine_seek_us(gpu_eng, 100000);
    vex_engine_play(gpu_eng);
    std::this_thread::sleep_for(std::chrono::milliseconds(160));
    vex_engine_pause(gpu_eng);
    VexPlaybackState play_st{};
    vex_engine_get_playback_state(gpu_eng, &play_st);
    CHECK(play_st.position_us > 100000, "playback advanced timeline position");

    vex_engine_step_frame(gpu_eng, 1);
    VexPlaybackState step_st{};
    vex_engine_get_playback_state(gpu_eng, &step_st);
    CHECK(step_st.position_us > play_st.position_us,
          "step_frame(+1) advanced playhead by 1 frame");

    // Regression: D3D11 GPU Playback + Move Clip, Trim, Change Track, Multi-Track,
    // Undo/Redo, Rapid Edits, and Triple-Buffer Reader Protection (no black flicker).
    vex_engine_set_preview_size(gpu_eng, 640, 360);
    std::this_thread::sleep_for(std::chrono::milliseconds(60));
    vex_engine_seek_us(gpu_eng, 150000);
    std::this_thread::sleep_for(std::chrono::milliseconds(60));

    // Hold a front GPU frame open while the engine renders new timeline edits
    const VexGpuFrame* held_frame = host.cb(640, 360, host.ud);
    CHECK(held_frame != nullptr && held_frame->handle != nullptr,
          "acquired GPU frame to hold across live timeline edits");
    HANDLE held_handle = held_frame->handle;
    auto held_rel_cb = held_frame->release_cb;
    void* held_rel_ctx = held_frame->release_ctx;

    vex_engine_play(gpu_eng);
    std::this_thread::sleep_for(std::chrono::milliseconds(60));

    // 1) Move clip during GPU playback
    nlohmann::json tl_moved = tl;
    tl_moved["clips"][0]["timelineStartUs"] = 50000;
    tl_moved["clips"][0]["durationUs"] = 1600000;
    tl_moved["clips"][0]["transitionIn"]["kind"] = "none";
    tl_moved["clips"][0]["transitionOut"]["kind"] = "none";
    CHECK(vex_engine_sync_timeline_json(gpu_eng, tl_moved.dump().c_str()),
          "GPU playback + Move Clip");
    std::this_thread::sleep_for(std::chrono::milliseconds(60));

    // 2) Trim clip during GPU playback
    nlohmann::json tl_trimmed = tl_moved;
    tl_trimmed["clips"][0]["sourceInUs"] = 300000;
    tl_trimmed["clips"][0]["durationUs"] = 1400000;
    CHECK(vex_engine_sync_timeline_json(gpu_eng, tl_trimmed.dump().c_str()),
          "GPU playback + Trim Clip");
    std::this_thread::sleep_for(std::chrono::milliseconds(60));

    // 3) Change track + multi-track same-source overlap during GPU playback
    nlohmann::json tl_multitrack = tl_trimmed;
    tl_multitrack["tracks"].push_back(
        {{"id", "v2"}, {"kind", "video"}, {"order", 2}, {"muted", false}, {"hidden", false}, {"volume", 1.0}});
    tl_multitrack["clips"][0]["trackId"] = "v2";
    tl_multitrack["clips"].push_back({
        {"id", "c_bg"},
        {"trackId", "v1"},
        {"kind", "video"},
        {"sourcePath", src_mp4},
        {"audioSourcePath", src_mp4},
        {"timelineStartUs", 0},
        {"durationUs", 1800000},
        {"sourceInUs", 0},
        {"speed", 1.0},
        {"volume", 0.5},
    });
    CHECK(vex_engine_sync_timeline_json(gpu_eng, tl_multitrack.dump().c_str()),
          "GPU playback + Change Track & Multi-track same source");
    std::this_thread::sleep_for(std::chrono::milliseconds(60));

    // 4) Undo / Redo during GPU playback
    CHECK(vex_engine_sync_timeline_json(gpu_eng, tl_trimmed.dump().c_str()),
          "GPU playback + Undo to trimmed");
    std::this_thread::sleep_for(std::chrono::milliseconds(40));
    CHECK(vex_engine_sync_timeline_json(gpu_eng, tl_multitrack.dump().c_str()),
          "GPU playback + Redo to multitrack");
    std::this_thread::sleep_for(std::chrono::milliseconds(40));

    // Verify held GPU surface was NOT cleared to black while subsequent frames rendered
    int held_non_black = 0;
    CHECK(readback_shared_d3d11_texture_non_black(held_handle, 640, 360,
                                                  &held_non_black),
          "readback held DXGI shared texture");
    CHECK(held_non_black > 50000,
          "held DXGI shared texture remained intact and non-black across edits");
    if (held_rel_cb) held_rel_cb(held_rel_ctx);

    // Also verify current front GPU surface is valid and non-black
    const VexGpuFrame* cur_gpu_frame = host.cb(640, 360, host.ud);
    CHECK(cur_gpu_frame != nullptr && cur_gpu_frame->handle != nullptr,
          "acquire current GPU frame after playback edits");
    int cur_non_black = 0;
    CHECK(readback_shared_d3d11_texture_non_black(cur_gpu_frame->handle, 640,
                                                  360, &cur_non_black),
          "readback current DXGI shared texture after edits");
    CHECK(cur_non_black > 50000,
          "current DXGI shared texture after playback edits is non-black");
    if (cur_gpu_frame->release_cb) {
      cur_gpu_frame->release_cb(cur_gpu_frame->release_ctx);
    }

    vex_engine_pause(gpu_eng);
    constexpr int vertical_w = 180;
    constexpr int vertical_h = 320;
    vex_engine_set_preview_size(gpu_eng, vertical_w, vertical_h);
    CHECK(vex_engine_sync_timeline_json(gpu_eng, vertical.dump().c_str()),
          "sync vertical composition to D3D11");
    vex_engine_get_playback_state(gpu_eng, &pst);
    const auto seek_before = pst.seek_completed;
    vex_engine_seek_us(gpu_eng, 150000);
    for (int attempt = 0; attempt < 80; ++attempt) {
      vex_engine_get_playback_state(gpu_eng, &pst);
      if (pst.seek_completed > seek_before) break;
      std::this_thread::sleep_for(std::chrono::milliseconds(25));
    }
    CHECK(pst.seek_completed > seek_before, "D3D11 vertical frame finished");
    const VexGpuFrame* surface = host.cb(vertical_w, vertical_h, host.ud);
    CHECK(surface != nullptr, "D3D11 vertical frame is available");
    std::vector<uint8_t> gpu_pixels;
    int non_black_vertical = 0;
    CHECK(readback_shared_d3d11_texture_non_black(
          surface->handle, vertical_w, vertical_h, &non_black_vertical, &gpu_pixels),
          "read the D3D11 vertical frame");
    if (surface->release_cb) surface->release_cb(surface->release_ctx);
    CHECK(has_vertical_regions(gpu_pixels, vertical_w, vertical_h),
          "D3D11 vertical foreground regions contain the expected colors");
    std::vector<uint8_t> cpu_pixels(vertical_w * vertical_h * 4);
    CHECK(vex_engine_render_frame_bgra(
          gpu_eng, 150000, vertical_w, vertical_h, cpu_pixels.data()),
          "render CPU reference at the same timestamp");
    uint64_t distance = 0;
    for (size_t i = 0; i < cpu_pixels.size(); ++i) {
      distance += std::abs(static_cast<int>(cpu_pixels[i]) - gpu_pixels[i]);
    }
    const double mean_error = static_cast<double>(distance) / cpu_pixels.size();
    std::cout << "Vertical CPU/D3D11 mean channel error: " << mean_error << "\n";
    CHECK(mean_error < 3.0, "vertical CPU/D3D11 pixel parity within 3 levels");
    // Regression (9.6.7.1): Flutter immediate-release protection & cross-device
    // GPU fence visibility. Acquire a frame and IMMEDIATELY call release_cb
    // (as Flutter's external_texture_d3d.cc does before ANGLE samples it), then
    // render multiple new solid/video frames; verify the released last_acquired
    // handle is NOT overwritten while Flutter hasn't acquired a newer frame.
    {
      vex_engine_pause(gpu_eng);
      vex_engine_set_preview_size(gpu_eng, 320, 180);
      nlohmann::json bg_red = {
          {"width", 320}, {"height", 180}, {"fpsNum", 30}, {"fpsDen", 1},
          {"backgroundArgb", uint32_t{0xFFE02020}},
          {"tracks", nlohmann::json::array()},
          {"clips", nlohmann::json::array()},
      };
      const int notif_red = host.notified.load();
      CHECK(vex_engine_sync_timeline_json(gpu_eng, bg_red.dump().c_str()),
            "sync red background timeline for last_acquired protection test");
      for (int i = 0; i < 60 && host.notified.load() <= notif_red; ++i) {
        std::this_thread::sleep_for(std::chrono::milliseconds(15));
      }
      CHECK(host.notified.load() > notif_red, "red background frame published");

      const VexGpuFrame* acq = host.cb(320, 180, host.ud);
      CHECK(acq != nullptr && acq->handle != nullptr,
            "acquire red front handle");
      HANDLE last_acq_handle = acq->handle;
      // Release immediately (active_readers drops to 0, mimicking Flutter).
      if (acq->release_cb) acq->release_cb(acq->release_ctx);

      // Render 8 distinct green/blue frames without calling host.cb again.
      for (int k = 0; k < 8; ++k) {
        nlohmann::json bg_other = bg_red;
        bg_other["backgroundArgb"] =
            (k % 2 == 0) ? uint32_t{0xFF20E020} : uint32_t{0xFF2020E0};
        const int before = host.notified.load();
        CHECK(vex_engine_sync_timeline_json(gpu_eng, bg_other.dump().c_str()),
              "sync subsequent solid frame");
        for (int i = 0; i < 60 && host.notified.load() <= before; ++i) {
          std::this_thread::sleep_for(std::chrono::milliseconds(15));
        }
        CHECK(host.notified.load() > before, "subsequent solid frame published");
      }

      // The previously acquired red handle must still contain red pixels on
      // a separate D3D11 device (never overwritten despite 8 new frames).
      std::vector<uint8_t> old_px;
      int old_nb = 0;
      CHECK(readback_shared_d3d11_texture_non_black(
                last_acq_handle, 320, 180, &old_nb, &old_px),
            "readback last_acquired shared handle after 8 renders");
      const auto* mid_old = pixel_at(old_px, 320, 180, 0.5, 0.5);
      CHECK(mid_old[2] > 200 && mid_old[1] < 60 && mid_old[0] < 60,
            "last_acquired GPU surface preserved red pixels after immediate release");

      // And the latest published front surface must be blue (k=7) and distinct.
      const VexGpuFrame* cur_blue = host.cb(320, 180, host.ud);
      CHECK(cur_blue != nullptr && cur_blue->handle != nullptr &&
                cur_blue->handle != last_acq_handle,
            "newest front handle differs from protected last_acquired handle");
      std::vector<uint8_t> new_px;
      int new_nb = 0;
      CHECK(readback_shared_d3d11_texture_non_black(
                cur_blue->handle, 320, 180, &new_nb, &new_px),
            "readback latest GPU surface immediately after notification");
      if (cur_blue->release_cb) cur_blue->release_cb(cur_blue->release_ctx);
      const auto* mid_new = pixel_at(new_px, 320, 180, 0.5, 0.5);
      CHECK(mid_new[0] > 200 && mid_new[1] < 60 && mid_new[2] < 60,
            "latest GPU surface immediately visible as blue on separate D3D11 device");
      std::cout << "D3D11 GPU fence & immediate-release ownership test: PASS\n";
    }

    vex_engine_destroy(gpu_eng);
    vex_clear_global_texture_host();
    CHECK(host.unregistered.load(), "GPU texture unregistered on engine destroy");
  }
#endif

  // Regression suite on CPU PixelBuffer host:
  // Playback + Move Clip, Trim, Change Track, Undo/Redo, Rapid consecutive edits,
  // Frame pacing verification (no dirty_frame spin loop), Monotonic decode PTS,
  // Scrubbing after edits, and Re-export after edits.
  {
    struct MockPixelHost {
      VexEngineCopyPixelFrameFn cb = nullptr;
      void* ud = nullptr;
      std::mutex mu;
      std::atomic<int> notified{0};
      std::atomic<int> black_frames_seen{0};
      std::atomic<bool> unregistered{false};
    } px_host;

    VexHostTextureCallbacks px_cbs{};
    px_cbs.host_context = &px_host;
    px_cbs.register_pixel_texture = [](void* ctx, VexEngineCopyPixelFrameFn cb,
                                       void* ud) -> int64_t {
      auto* h = static_cast<MockPixelHost*>(ctx);
      std::lock_guard<std::mutex> lock(h->mu);
      h->cb = cb;
      h->ud = ud;
      return 77;
    };
    px_cbs.unregister_texture = [](void* ctx, int64_t tid) {
      if (tid == 77) static_cast<MockPixelHost*>(ctx)->unregistered.store(true);
    };
    px_cbs.mark_frame_available = [](void* ctx, int64_t tid) -> bool {
      if (tid != 77) return false;
      auto* h = static_cast<MockPixelHost*>(ctx);
      std::lock_guard<std::mutex> lock(h->mu);
      if (h->cb && h->ud) {
        const VexPixelFrame* pf = h->cb(640, 360, h->ud);
        if (!pf || !pf->bgra_data || pf->width != 640 || pf->height != 360) {
          h->black_frames_seen.fetch_add(1);
        } else {
          int nb = count_non_black_pixels(pf->bgra_data, pf->width * pf->height * 4);
          if (nb < 50000) {
            h->black_frames_seen.fetch_add(1);
          }
          if (pf->release_cb) pf->release_cb(pf->release_ctx);
        }
      }
      h->notified.fetch_add(1);
      return true;
    };

    vex_set_global_texture_host(&px_cbs);
    VexEngine* cpu_eng = vex_engine_create(640, 360, 64);
    CHECK(cpu_eng != nullptr, "create CPU pixel-buffer engine");
    CHECK(vex_engine_get_texture_id(cpu_eng) == 77,
          "CPU pixel texture id registered");

    nlohmann::json base_tl = {
        {"width", 640},
        {"height", 360},
        {"fpsNum", 30},
        {"fpsDen", 1},
        {"tracks",
         {
             {{"id", "v1"}, {"kind", "video"}, {"order", 0}, {"muted", false}, {"hidden", false}, {"volume", 1.0}},
             {{"id", "v2"}, {"kind", "video"}, {"order", 1}, {"muted", false}, {"hidden", false}, {"volume", 1.0}},
         }},
        {"clips",
         {{
             {"id", "clip_main"},
             {"trackId", "v1"},
             {"kind", "video"},
             {"sourcePath", src_mp4},
             {"audioSourcePath", src_mp4},
             {"timelineStartUs", 0},
             {"durationUs", 1800000},
             {"sourceInUs", 0},
             {"speed", 1.0},
             {"volume", 0.8},
         }}},
    };

    CHECK(vex_engine_sync_timeline_json(cpu_eng, base_tl.dump().c_str()),
          "sync base timeline on CPU engine");
    for (int i = 0; i < 40 && px_host.notified.load() < 1; ++i) {
      std::this_thread::sleep_for(std::chrono::milliseconds(15));
    }
    CHECK(px_host.notified.load() >= 1, "initial frame rendered on CPU engine");
    CHECK(px_host.black_frames_seen.load() == 0,
          "initial CPU frame has no black flicker");

    // Start playback and perform timeline edits during active playback
    vex_engine_seek_us(cpu_eng, 100000);
    vex_engine_play(cpu_eng);
    std::this_thread::sleep_for(std::chrono::milliseconds(70));

    // A) Playback + Move Clip
    nlohmann::json move_tl = base_tl;
    move_tl["clips"][0]["timelineStartUs"] = 40000;
    CHECK(vex_engine_sync_timeline_json(cpu_eng, move_tl.dump().c_str()),
          "CPU playback + Move Clip");
    std::this_thread::sleep_for(std::chrono::milliseconds(70));

    // Verify render_loop is properly paced after timeline edit (not spinning at 1000+ Hz)
    VexPlaybackState st_before_pace{};
    vex_engine_get_playback_state(cpu_eng, &st_before_pace);
    std::this_thread::sleep_for(std::chrono::milliseconds(100));
    VexPlaybackState st_after_pace{};
    vex_engine_get_playback_state(cpu_eng, &st_after_pace);
    const int64_t frames_in_100ms =
        st_after_pace.frames_rendered - st_before_pace.frames_rendered;
    CHECK(frames_in_100ms >= 1 && frames_in_100ms <= 12,
          "render_loop stays paced at ~30fps after timeline edit during playback");

    // B) Playback + Trim Clip
    nlohmann::json trim_tl = move_tl;
    trim_tl["clips"][0]["sourceInUs"] = 120000;
    trim_tl["clips"][0]["durationUs"] = 1600000;
    CHECK(vex_engine_sync_timeline_json(cpu_eng, trim_tl.dump().c_str()),
          "CPU playback + Trim Clip");
    std::this_thread::sleep_for(std::chrono::milliseconds(70));

    // C) Playback + Change Track
    nlohmann::json track_tl = trim_tl;
    track_tl["clips"][0]["trackId"] = "v2";
    CHECK(vex_engine_sync_timeline_json(cpu_eng, track_tl.dump().c_str()),
          "CPU playback + Change Track (v1 -> v2)");
    std::this_thread::sleep_for(std::chrono::milliseconds(70));

    // D) Playback + Undo / Redo
    CHECK(vex_engine_sync_timeline_json(cpu_eng, trim_tl.dump().c_str()),
          "CPU playback + Undo");
    std::this_thread::sleep_for(std::chrono::milliseconds(50));
    CHECK(vex_engine_sync_timeline_json(cpu_eng, track_tl.dump().c_str()),
          "CPU playback + Redo");
    std::this_thread::sleep_for(std::chrono::milliseconds(50));

    // E) Rapid consecutive timeline updates during playback (25 rapid edits)
    for (int k = 0; k < 25; ++k) {
      nlohmann::json rapid_tl = track_tl;
      rapid_tl["clips"][0]["timelineStartUs"] = (k % 5) * 10000;
      rapid_tl["clips"][0]["sourceInUs"] = (k % 6) * 20000;
      rapid_tl["clips"][0]["trackId"] = (k % 2 == 0) ? "v1" : "v2";
      CHECK(vex_engine_sync_timeline_json(cpu_eng, rapid_tl.dump().c_str()),
            "rapid consecutive timeline sync during playback");
      std::this_thread::sleep_for(std::chrono::milliseconds(4));
    }
    std::this_thread::sleep_for(std::chrono::milliseconds(90));
    vex_engine_pause(cpu_eng);

    CHECK(px_host.black_frames_seen.load() == 0,
          "zero black/empty frames published across all playback timeline edits");

    // F) Scrubbing after editing + monotonic frame progression check
    CHECK(vex_engine_sync_timeline_json(cpu_eng, base_tl.dump().c_str()),
          "restore base timeline for scrubbing monotonicity check");
    double prev_cx = -1.0;
    for (int step = 0; step < 12; ++step) {
      const int64_t ts_us = step * 80000;  // 0.0s .. 0.88s
      vex_engine_seek_us(cpu_eng, ts_us);
      std::vector<uint8_t> scrub_buf(640 * 360 * 4, 0);
      CHECK(vex_engine_render_frame_bgra(cpu_eng, ts_us, 640, 360,
                                         scrub_buf.data()),
            "render frame during scrubbing after edit");
      CHECK(count_non_black_pixels(scrub_buf.data(), scrub_buf.size()) > 50000,
            "scrubbed frame after edit is non-black");
      double cx = compute_orange_box_x_centroid(scrub_buf.data(), 640, 360);
      CHECK(cx > 0.0, "detected moving orange box in scrubbed frame");
      if (prev_cx >= 0.0) {
        CHECK(cx >= prev_cx - 0.5,
              "moving box X-centroid advances monotonically without backward frame flicker");
      }
      prev_cx = cx;
    }

    // G) Re-export after timeline edits
    const std::string out_mp4_after_edits =
        (tmp_dir / "exported_after_edits.mp4").string();
    std::remove(out_mp4_after_edits.c_str());
    nlohmann::json edited_for_export = base_tl;
    edited_for_export["clips"][0]["timelineStartUs"] = 0;
    edited_for_export["clips"][0]["sourceInUs"] = 200000;
    edited_for_export["clips"][0]["durationUs"] = 1000000;  // 1.0s
    CHECK(vex_engine_sync_timeline_json(cpu_eng,
                                        edited_for_export.dump().c_str()),
          "sync edited 1.0s timeline before second export");

    nlohmann::json exp2_spec = {
        {"outputPath", out_mp4_after_edits},
        {"width", 640},
        {"height", 360},
        {"fpsNum", 30},
        {"fpsDen", 1},
        {"videoBitrateKbps", 1500},
        {"audioBitrateKbps", 128},
        {"preferredEncoder", "auto"},
        {"timeline", edited_for_export},
    };
    VexExportJob* job2 = vex_export_start(cpu_eng, exp2_spec.dump().c_str());
    CHECK(job2 != nullptr, "start second export job after edits");
    VexExportStatus st2{};
    for (int iter = 0; iter < 300; ++iter) {
      vex_export_poll(job2, &st2);
      if (st2.state >= 2) break;
      std::this_thread::sleep_for(std::chrono::milliseconds(50));
    }
    CHECK(st2.state == 2, "second export after timeline edits completed cleanly");
    vex_export_destroy(job2);

    VexMediaInfo out2_info{};
    CHECK(vex_probe_media(out_mp4_after_edits.c_str(), &out2_info),
          "probe second exported MP4");
    CHECK(out2_info.valid == 1 && out2_info.has_video == 1 &&
              out2_info.duration_us >= 850000 &&
              out2_info.duration_us <= 1200000,
          "second exported MP4 matches edited ~1.0s duration");
    std::remove(out_mp4_after_edits.c_str());

    // H) Keyframe animation evaluation (Transform & Opacity across multiple tracks)
    nlohmann::json kf_tl = base_tl;
    kf_tl["clips"][0]["timelineStartUs"] = 0;
    kf_tl["clips"][0]["sourceInUs"] = 0;
    kf_tl["clips"][0]["durationUs"] = 1000000;
    kf_tl["clips"][0]["transform"] = {
        {"posX", 0.0},
        {"posY", 0.0},
        {"scaleX", 1.0},
        {"scaleY", 1.0},
        {"rotationDeg", 0.0},
        {"opacity", 1.0},
        {"keyframes",
         {
             {"opacity",
              {
                  {"enabled", true},
                  {"keyframes",
                   nlohmann::json::array({
                       {{"id", "k1"},
                        {"offsetUs", 0},
                        {"value", 0.1},
                        {"interpolation", "linear"}},
                       {{"id", "k2"},
                        {"offsetUs", 1000000},
                        {"value", 1.0},
                        {"interpolation", "linear"}},
                   })},
              }},
             {"scaleX",
              {
                  {"enabled", true},
                  {"keyframes",
                   nlohmann::json::array({
                       {{"id", "s1"},
                        {"offsetUs", 0},
                        {"value", 0.25},
                        {"interpolation", "ease_in_out"}},
                       {{"id", "s2"},
                        {"offsetUs", 1000000},
                        {"value", 1.0},
                        {"interpolation", "ease_in_out"}},
                   })},
              }},
             {"scaleY",
              {
                  {"enabled", true},
                  {"keyframes",
                   nlohmann::json::array({
                       {{"id", "sy1"},
                        {"offsetUs", 0},
                        {"value", 0.25},
                        {"interpolation", "ease_in_out"}},
                       {{"id", "sy2"},
                        {"offsetUs", 1000000},
                        {"value", 1.0},
                        {"interpolation", "ease_in_out"}},
                   })},
              }},
         }},
    };
    CHECK(vex_engine_sync_timeline_json(cpu_eng, kf_tl.dump().c_str()),
          "sync keyframed timeline JSON");

    std::vector<uint8_t> kf_start_buf(640 * 360 * 4, 0);
    std::vector<uint8_t> kf_mid_buf(640 * 360 * 4, 0);
    std::vector<uint8_t> kf_end_buf(640 * 360 * 4, 0);
    CHECK(vex_engine_render_frame_bgra(cpu_eng, 0, 640, 360,
                                       kf_start_buf.data()),
          "render keyframe at t=0.0s");
    CHECK(vex_engine_render_frame_bgra(cpu_eng, 500000, 640, 360,
                                       kf_mid_buf.data()),
          "render keyframe at t=0.5s");
    CHECK(vex_engine_render_frame_bgra(cpu_eng, 990000, 640, 360,
                                       kf_end_buf.data()),
          "render keyframe at t=0.99s");

    const int nb_start =
        count_non_black_pixels(kf_start_buf.data(), kf_start_buf.size());
    const int nb_mid =
        count_non_black_pixels(kf_mid_buf.data(), kf_mid_buf.size());
    const int nb_end =
        count_non_black_pixels(kf_end_buf.data(), kf_end_buf.size());
    CHECK(nb_start > 1000 && nb_mid > nb_start * 2 && nb_end > nb_mid * 2,
          "keyframed scale & opacity monotonically increase active pixel coverage across 0s -> 0.5s -> 1.0s");

    vex_engine_destroy(cpu_eng);
    vex_clear_global_texture_host();
    CHECK(px_host.unregistered.load(),
          "CPU pixel texture unregistered on engine destroy");
  }

  // Stage 9.6.7.2 unit tests: frame grid pacer, bounded prefetch queue, and
  // preview-sized sws_scale conversion without stale resolution cache hits.
  {
    // 1. Deterministic 600-iteration frame grid test (60 fps + 59.94 fps)
    for (const auto& fps : std::array<std::pair<int32_t, int32_t>, 2>{
             {{60, 1}, {60000, 1001}}}) {
      vexumi::PlaybackFrameGrid grid;
      const int64_t t0_us = 1000000;  // arbitrary monotonic start
      const int64_t dur_us = vexumi::frame_index_to_us(700, fps.first, fps.second);
      grid.reset(0, fps.first, fps.second, t0_us);

      int64_t sim_wall_us = t0_us;
      int64_t total_skipped = 0;
      for (int64_t expected = 0; expected < 600; ++expected) {
        const auto step = grid.plan_next_frame(sim_wall_us, dur_us);
        CHECK(!step.reached_end, "grid should not reach end before 600 frames");
        CHECK(step.frame_index == expected,
              "grid produces exact sequential frame indices with zero skips or repeats");
        CHECK(step.skipped_frames == 0,
              "grid skips 0 frames under normal OS sleep oversleep");
        total_skipped += step.skipped_frames;
        // Simulate OS timer oversleep between 700us and 1800us every frame.
        const int64_t oversleep_us = 700 + ((expected * 197) % 1101);
        sim_wall_us = std::max(sim_wall_us, step.deadline_wall_us) + oversleep_us;
        grid.commit_frame(step.frame_index);
      }
      CHECK(total_skipped == 0, "zero skipped frames across 600 iterations");
      // Next deadline must still be anchored to exact grid (no accumulated oversleep drift).
      const auto next_step = grid.plan_next_frame(sim_wall_us, dur_us);
      const int64_t exact_600_us =
          vexumi::frame_index_to_us(600, fps.first, fps.second);
      CHECK(next_step.deadline_wall_us == t0_us + exact_600_us,
            "absolute deadlines accumulate zero sleep-oversleep drift");
    }

    // 2. Audio clock PLL lock (jitter filtering + drift tracking + snap)
    {
      vexumi::PlaybackFrameGrid grid;
      const int64_t t0 = 5000000;
      grid.reset(0, 60, 1, t0);
      for (int i = 1; i <= 200; ++i) {
        const int64_t wall = t0 + i * 10000LL;
        const int64_t jitter = (i % 2 == 0) ? 600 : -600;
        const int64_t drift = i * 5;  // +500ppm audio faster than wall
        grid.sync_audio_clock(i * 10000LL + drift + jitter, wall);
      }
      const int64_t media_at_2s = grid.media_time_at(t0 + 2000000LL);
      CHECK(std::abs(media_at_2s - (2000000LL + 1000LL)) < 500,
            "audio PLL tracks steady clock drift within 0.5ms while filtering jitter");
      // Large 120ms jump should snap immediately.
      grid.sync_audio_clock(2120000LL, t0 + 2000000LL);
      CHECK(std::abs(grid.media_time_at(t0 + 2000000LL) - 2120000LL) < 100,
            "audio clock snap handles >50ms discontinuity");
    }

    // 3. Catchup when behind by multiple frames & EOF detection
    {
      vexumi::PlaybackFrameGrid grid;
      const int64_t t0 = 100000;
      const int64_t dur = 1000000;  // 1s = 60 frames
      grid.reset(0, 60, 1, t0);
      grid.commit_frame(0);  // next is frame 1 (16667us)
      // Jump wall clock ahead to 70ms (frame 4 is at 66667us, frame 5 at 83333us)
      const auto catchup = grid.plan_next_frame(t0 + 70000, dur);
      CHECK(!catchup.reached_end && catchup.frame_index == 4 &&
                catchup.skipped_frames == 3,
            "grid skips straight to current frame when >1 frame behind");
      grid.commit_frame(catchup.frame_index);
      const auto eof = grid.plan_next_frame(t0 + 1050000, dur);
      CHECK(eof.reached_end && eof.target_us == dur,
            "grid detects end-of-timeline cleanly");
    }

    // 4. BoundedPrefetchQueue concurrency, capacity bound, and catchup jump
    {
      vexumi::BoundedPrefetchQueue<int> q(4);
      const uint64_t ep = q.start_session(0);
      std::atomic<size_t> max_seen_size{0};
      std::thread prod([&]() {
        uint64_t job_ep = 0;
        int64_t frame_idx = 0;
        while (q.wait_next_job(job_ep, frame_idx)) {
          if (frame_idx >= 80) {
            q.mark_eof(job_ep);
            continue;
          }
          q.push(job_ep, frame_idx, frame_idx * 16667, static_cast<int>(frame_idx));
          const size_t cur_sz = q.size();
          size_t prev = max_seen_size.load();
          while (cur_sz > prev && !max_seen_size.compare_exchange_weak(prev, cur_sz)) {}
        }
      });
      struct ProdGuard {
        vexumi::BoundedPrefetchQueue<int>& queue;
        std::thread& thread;
        ~ProdGuard() {
          queue.shutdown();
          if (thread.joinable()) thread.join();
        }
      } prod_guard{q, prod};

      vexumi::BoundedPrefetchQueue<int>::Entry e{};
      for (int64_t f = 0; f < 30; ++f) {
        CHECK(q.pop_for_frame(ep, f, e, []() { return false; }),
              "prefetch queue yields sequential frame");
        CHECK(e.frame_index == f && e.payload == f,
              "prefetch queue preserves exact frame index and payload");
        if (f % 10 == 0) {
          std::this_thread::sleep_for(std::chrono::milliseconds(2));
        }
      }
      // Jump ahead from 30 to 50 (simulating catchup skip)
      CHECK(q.pop_for_frame(ep, 50, e, []() { return false; }),
            "prefetch queue catches up cleanly on frame jump");
      CHECK(e.frame_index == 50 && e.payload == 50,
            "prefetch queue skips directly to jumped frame 50");
      CHECK(max_seen_size.load() <= 4,
            "prefetch queue never exceeds bounded capacity of 4 frames");
    }

    // 5. Preview-size sws_scale conversion & cache resolution isolation
    {
      vexumi::FrameCache cache(32ULL * 1024 * 1024);
      vexumi::VideoSourceDecoder dec(src_mp4, false, false);
      CHECK(dec.is_open(), "open synthetic mp4 for scaled decode check");
      auto half = dec.decode_frame_at(100000, &cache, 320, 180);
      CHECK(half && half->width == 320 && half->height == 180,
            "preview sws_scale decodes directly to requested 320x180 size");
      CHECK(count_non_black_pixels(half->pixels.data(), half->pixels.size()) > 10000,
            "preview-scaled frame is non-black");
      // Requesting full resolution at the same timestamp must not return 320x180.
      auto full = dec.decode_frame_at(100000, &cache, 640, 360);
      CHECK(full && full->width == 640 && full->height == 360,
            "full-res decode after preview decode returns 640x360 without stale cache hit");
    }
    std::cout << "Stage 9.6.7.2 frame grid & prefetch unit tests: PASS\n";
  }

  // Stage 9.6.7.3 unit tests: last-wins seek coalescing, abort policy, and
  // live rapid-scrub settling without discarding finished frames.
  {
    // 1. SeekCoalescer state transitions (single seek, burst coalescing, exact settle)
    vexumi::SeekCoalescer sc;
    sc.reset(0);
    CHECK(!sc.has_pending_work(), "fresh seek coalescer has no pending work");

    // Single seek -> exact decode on first pass
    const uint64_t g1 = sc.request_seek(500000, 1000000);
    auto j1 = sc.begin_render(1001000);
    CHECK(j1.has_work && j1.generation == g1 && j1.target_us == 500000 &&
              !j1.fast_scrub,
          "single seek schedules exact render immediately");
    CHECK(!sc.should_abort_decode(j1.generation, j1.target_us, 1001000, 1080000),
          "uncontested seek never aborts");

    // Burst of 10 rapid seeks arrives while j1 is finishing -> j1 still publishes,
    // then coalescer jumps straight to the last target (seek #11).
    uint64_t last_g = g1;
    for (int i = 1; i <= 10; ++i) {
      last_g = sc.request_seek(500000 + i * 100000, 1001000 + i * 3000);
    }
    const bool more_after_j1 =
        sc.finish_render(j1.generation, j1.target_us, true, true, 1032000);
    CHECK(more_after_j1 && sc.rendered_generation() == g1,
          "finished frame is recorded/published and triggers latest seek");

    // Next job coalesces all 10 requests straight to 1,500,000us in fast_scrub mode.
    auto j2 = sc.begin_render(1033000);
    CHECK(j2.has_work && j2.generation == last_g && j2.target_us == 1500000 &&
              j2.fast_scrub,
          "rapid burst coalesces to latest target in fast_scrub mode");

    // Fast preview publishes (exact=false) -> still needs exact settle pass!
    const bool more_after_fast =
        sc.finish_render(j2.generation, j2.target_us, false, true, 1045000);
    CHECK(more_after_fast && !sc.rendered_exact(),
          "fast_scrub publish schedules exact settle pass");

    // No new seeks arrived after release -> settle pass runs exact.
    auto j3 = sc.begin_render(1046000);
    CHECK(j3.has_work && j3.generation == last_g && j3.target_us == 1500000 &&
              !j3.fast_scrub,
          "settle pass runs exact decode for final released target");
    const bool more_after_exact =
        sc.finish_render(j3.generation, j3.target_us, true, true, 1090000);
    CHECK(!more_after_exact && sc.rendered_exact() && !sc.has_pending_work(),
          "exact settle completes coalesced seek cleanly");

    // 2. Interruptible decode policy for distant superseded seeks
    const uint64_t g_old = sc.request_seek(100000, 2000000);
    const auto j_old = sc.begin_render(2000000);
    // Distant seek arrives 5ms later: shouldn't abort before 20ms min elapsed
    sc.request_seek(900000, 2005000);
    CHECK(!sc.should_abort_decode(j_old.generation, j_old.target_us, 2000000,
                                  2010000),
          "does not abort before 20ms minimum decode slice");
    // Refresh last_publish_wall_us so starvation guard isn't active
    sc.finish_render(g_old - 1, 0, true, true, 2000000);
    CHECK(sc.should_abort_decode(j_old.generation, j_old.target_us, 2000000,
                                 2025000),
          "aborts superseded distant decode after 20ms");

    // 3. Live engine rapid scrub test: publishes intermediate frames, zero black,
    //    settles cleanly on final target.
    struct ScrubHost {
      std::mutex mu;
      VexEngineCopyPixelFrameFn cb = nullptr;
      void* ud = nullptr;
      std::atomic<int> published{0};
      std::atomic<int> black_frames{0};
    } scrub_host;

    VexHostTextureCallbacks sc_cbs{};
    sc_cbs.host_context = &scrub_host;
    sc_cbs.register_pixel_texture = [](void* ctx, VexEngineCopyPixelFrameFn cb,
                                       void* ud) -> int64_t {
      auto* h = static_cast<ScrubHost*>(ctx);
      std::lock_guard<std::mutex> lock(h->mu);
      h->cb = cb;
      h->ud = ud;
      return 88;
    };
    sc_cbs.unregister_texture = [](void*, int64_t) {};
    sc_cbs.mark_frame_available = [](void* ctx, int64_t tid) -> bool {
      if (tid != 88) return false;
      auto* h = static_cast<ScrubHost*>(ctx);
      std::lock_guard<std::mutex> lock(h->mu);
      if (h->cb && h->ud) {
        const VexPixelFrame* pf = h->cb(640, 360, h->ud);
        if (!pf || !pf->bgra_data ||
            count_non_black_pixels(pf->bgra_data, pf->width * pf->height * 4) <
                50000) {
          h->black_frames.fetch_add(1);
        }
        if (pf && pf->release_cb) pf->release_cb(pf->release_ctx);
      }
      h->published.fetch_add(1);
      return true;
    };

    vex_set_global_texture_host(&sc_cbs);
    VexEngine* sc_eng = vex_engine_create(640, 360, 64);
    nlohmann::json sc_tl = {
        {"width", 640},
        {"height", 360},
        {"fpsNum", 30},
        {"fpsDen", 1},
        {"tracks",
         {{{"id", "v1"},
           {"kind", "video"},
           {"order", 0},
           {"muted", false},
           {"hidden", false},
           {"volume", 1.0}}}},
        {"clips",
         {{{"id", "clip_scrub"},
           {"trackId", "v1"},
           {"kind", "video"},
           {"sourcePath", src_mp4},
           {"audioSourcePath", src_mp4},
           {"timelineStartUs", 0},
           {"durationUs", 1800000},
           {"sourceInUs", 0},
           {"speed", 1.0},
           {"volume", 0.5}}}},
    };
    CHECK(vex_engine_sync_timeline_json(sc_eng, sc_tl.dump().c_str()),
          "sync timeline for rapid scrub test");
    for (int i = 0; i < 40 && scrub_host.published.load() < 1; ++i) {
      std::this_thread::sleep_for(std::chrono::milliseconds(15));
    }
    const int before_pub = scrub_host.published.load();
    for (int k = 0; k < 40; ++k) {
      vex_engine_seek_us(sc_eng, static_cast<int64_t>(k) * 30000);
      std::this_thread::sleep_for(std::chrono::milliseconds(4));
    }
    const int64_t final_target_us = 1200000;
    vex_engine_seek_us(sc_eng, final_target_us);

    VexPlaybackState sc_st{};
    for (int i = 0; i < 60; ++i) {
      vex_engine_get_playback_state(sc_eng, &sc_st);
      if (!sc_st.is_seeking && sc_st.seek_completed >= 1) break;
      std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    CHECK(!sc_st.is_seeking && sc_st.position_us == final_target_us,
          "rapid scrub settles on exact final target");
    CHECK(scrub_host.published.load() - before_pub >= 3,
          "rapid scrub publishes multiple frames instead of discarding them");
    CHECK(scrub_host.black_frames.load() == 0,
          "rapid scrub publishes zero black frames");

    vex_engine_destroy(sc_eng);
    vex_clear_global_texture_host();
    std::cout << "Stage 9.6.7.3 seek coalescing unit tests: PASS\n";
  }

  // Stage 9.6.7.4: Lightweight clip transform preview & non-discarding edits.
  {
    struct TransformHost {
      std::atomic<int> published{0};
      VexEngine* engine = nullptr;
      VexEngineCopyPixelFrameFn copy_fn = nullptr;
      void* copy_ctx = nullptr;
    } th;

    VexHostTextureCallbacks t_cbs{};
    t_cbs.host_context = &th;
    t_cbs.register_pixel_texture = [](void* ctx, VexEngineCopyPixelFrameFn fn,
                                      void* fn_ctx) -> int64_t {
      auto* h = static_cast<TransformHost*>(ctx);
      h->copy_fn = fn;
      h->copy_ctx = fn_ctx;
      return 91;
    };
    t_cbs.mark_frame_available = [](void* ctx, int64_t) -> bool {
      auto* h = static_cast<TransformHost*>(ctx);
      if (h->copy_fn) {
        const VexPixelFrame* pf = h->copy_fn(320, 180, h->copy_ctx);
        if (pf && pf->release_cb) pf->release_cb(pf->release_ctx);
      }
      h->published.fetch_add(1);
      return true;
    };

    vex_set_global_texture_host(&t_cbs);
    VexEngine* tr_eng = vex_engine_create(320, 180, 32);
    const nlohmann::json tr_tl = {
        {"width", 320},
        {"height", 180},
        {"fpsNum", 30},
        {"fpsDen", 1},
        {"tracks",
         {{{"id", "v1"},
           {"kind", "video"},
           {"order", 0},
           {"muted", false},
           {"hidden", false},
           {"volume", 1.0}},
          {{"id", "t1"},
           {"kind", "text"},
           {"order", 1},
           {"muted", false},
           {"hidden", false},
           {"volume", 1.0}}}},
        {"clips",
         {{{"id", "clip_bg"},
           {"trackId", "v1"},
           {"kind", "video"},
           {"sourcePath", src_mp4},
           {"audioSourcePath", src_mp4},
           {"timelineStartUs", 0},
           {"durationUs", 1200000},
           {"sourceInUs", 0},
           {"speed", 1.0},
           {"volume", 0.5}},
          {{"id", "clip_txt"},
           {"trackId", "t1"},
           {"kind", "text"},
           {"timelineStartUs", 0},
           {"durationUs", 1200000},
           {"transform",
            {{"posX", 0.0},
             {"posY", 0.0},
             {"scaleX", 1.0},
             {"scaleY", 1.0},
             {"rotationDeg", 0.0},
             {"opacity", 1.0}}},
           {"text",
            {{"content", "DRAG"},
             {"fontFamily", "Segoe UI"},
             {"fontSize", 48.0},
             {"colorArgb", 0xFFFFFFFF}}}}}},
    };
    const std::string tl_json = tr_tl.dump();
    CHECK(vex_engine_sync_timeline_json(tr_eng, tl_json.c_str()),
          "sync timeline for transform preview test");

    std::vector<uint8_t> before_px(320 * 180 * 4);
    std::vector<uint8_t> moved_px(320 * 180 * 4);
    std::vector<uint8_t> restored_px(320 * 180 * 4);
    CHECK(vex_engine_render_frame_bgra(tr_eng, 200000, 320, 180,
                                       before_px.data()),
          "render initial frame before transform preview");

    const double bad_nan[6] = {std::numeric_limits<double>::quiet_NaN(), 0, 1,
                               1, 0, 1};
    CHECK(!vex_engine_preview_clip_transform(tr_eng, "clip_txt", bad_nan),
          "reject non-finite transform preview");
    const double valid_tr[6] = {0.5, -0.35, 1.0, 1.0, 0.0, 1.0};
    CHECK(!vex_engine_preview_clip_transform(tr_eng, "missing_clip", valid_tr),
          "reject missing clip in transform preview");
    CHECK(vex_engine_preview_clip_transform(tr_eng, "clip_txt", valid_tr),
          "apply lightweight transform preview");
    CHECK(vex_engine_render_frame_bgra(tr_eng, 200000, 320, 180,
                                       moved_px.data()),
          "render frame after transform preview");
    CHECK(before_px != moved_px,
          "transform preview visibly moves rendered text clip");

    // Re-syncing the original JSON must not be skipped after preview_transform
    // cleared last_timeline_json.
    CHECK(vex_engine_sync_timeline_json(tr_eng, tl_json.c_str()),
          "re-sync original JSON after transform preview");
    CHECK(vex_engine_render_frame_bgra(tr_eng, 200000, 320, 180,
                                       restored_px.data()),
          "render frame after re-syncing original JSON");
    CHECK(restored_px == before_px,
          "original JSON restores exact pixels after transform preview");

    // Rapid burst of transform previews must not discard in-flight renders.
    for (int i = 0; i < 40 && th.published.load() < 1; ++i) {
      std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    VexPlaybackState st_before{};
    vex_engine_get_playback_state(tr_eng, &st_before);
    const int pub_before = th.published.load();
    for (int k = 0; k < 30; ++k) {
      const double tr[6] = {-0.5 + k * 0.03, 0.2, 1.0, 1.0, 0.0, 1.0};
      CHECK(vex_engine_preview_clip_transform(tr_eng, "clip_txt", tr),
            "rapid transform preview succeeds");
      std::this_thread::sleep_for(std::chrono::milliseconds(2));
    }
    for (int i = 0; i < 50 && th.published.load() <= pub_before; ++i) {
      std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    VexPlaybackState st_after{};
    vex_engine_get_playback_state(tr_eng, &st_after);
    CHECK(th.published.load() > pub_before,
          "rapid transform previews publish updated frames");
    CHECK(st_after.stale_frames_dropped == st_before.stale_frames_dropped,
          "transform previews discard zero in-flight renders");

    vex_engine_destroy(tr_eng);
    vex_clear_global_texture_host();
    std::cout << "Stage 9.6.7.4 transform preview unit tests: PASS\n";
  }

  // Stage 9.6.9.1: GPU BGRA->NV12 shader accuracy, GPU/CPU compositor parity,
  // and CPU fallback export tests.
#if defined(_WIN32)
  {
    // 1. BGRA -> NV12 shader test on known colors vs libswscale (tolerance <= 1)
    struct NamedRgb {
      const char* name;
      uint8_t r, g, b;
    };
    const NamedRgb kColors[] = {
        {"black", 0, 0, 0},       {"white", 255, 255, 255},
        {"red", 255, 0, 0},       {"green", 0, 255, 0},
        {"blue", 0, 0, 255},      {"yellow", 255, 255, 0},
        {"cyan", 0, 255, 255},    {"magenta", 255, 0, 255},
        {"gray128", 128, 128, 128}, {"yellow253", 253, 253, 0},
        {"red253", 253, 0, 0},    {"green254", 0, 254, 0},
    };
    const int32_t kBlockW = 16;
    const int32_t kW = static_cast<int32_t>(std::size(kColors)) * kBlockW;
    const int32_t kH = 16;
    std::vector<uint8_t> bgra(static_cast<size_t>(kW) * kH * 4, 255);
    for (size_t ci = 0; ci < std::size(kColors); ++ci) {
      for (int32_t y = 0; y < kH; ++y) {
        for (int32_t x = 0; x < kBlockW; ++x) {
          const size_t off =
              (static_cast<size_t>(y) * kW + ci * kBlockW + x) * 4;
          bgra[off + 0] = kColors[ci].b;
          bgra[off + 1] = kColors[ci].g;
          bgra[off + 2] = kColors[ci].r;
          bgra[off + 3] = 255;
        }
      }
    }

    vexumi::GpuCompositorD3D11 gpu;
    CHECK(gpu.init_offscreen_export(kW, kH),
          "init offscreen D3D11 export compositor for NV12 shader test");

    std::vector<uint8_t> gpu_y(static_cast<size_t>(kW) * kH, 0);
    std::vector<uint8_t> gpu_uv(static_cast<size_t>(kW) * (kH / 2), 0);
    CHECK(gpu.convert_bgra_to_nv12(bgra.data(), kW, kH, gpu_y.data(), kW,
                                   gpu_uv.data(), kW),
          "run GPU BGRA->NV12 shader");

    // Reference via libswscale SWS_BILINEAR (exact same path as 9.6.7 export)
    SwsContext* sws = sws_getContext(kW, kH, AV_PIX_FMT_BGRA, kW, kH,
                                     AV_PIX_FMT_NV12, SWS_BILINEAR, nullptr,
                                     nullptr, nullptr);
    CHECK(sws != nullptr, "create reference sws_scale BGRA->NV12 context");
    std::vector<uint8_t> ref_y(static_cast<size_t>(kW) * kH, 0);
    std::vector<uint8_t> ref_uv(static_cast<size_t>(kW) * (kH / 2), 0);
    const uint8_t* src_s[4] = {bgra.data(), nullptr, nullptr, nullptr};
    int src_ls[4] = {kW * 4, 0, 0, 0};
    uint8_t* dst_s[4] = {ref_y.data(), ref_uv.data(), nullptr, nullptr};
    int dst_ls[4] = {kW, kW, 0, 0};
    sws_scale(sws, src_s, src_ls, 0, kH, dst_s, dst_ls);
    sws_freeContext(sws);

    int max_y_diff = 0, max_u_diff = 0, max_v_diff = 0;
    for (size_t ci = 0; ci < std::size(kColors); ++ci) {
      const int32_t cx = static_cast<int32_t>(ci) * kBlockW + kBlockW / 2;
      const int32_t cy = kH / 2;
      const int gy = gpu_y[static_cast<size_t>(cy) * kW + cx];
      const int ry = ref_y[static_cast<size_t>(cy) * kW + cx];
      const size_t uv_off =
          static_cast<size_t>(cy / 2) * kW + static_cast<size_t>(cx / 2) * 2;
      const int gu = gpu_uv[uv_off + 0], ru = ref_uv[uv_off + 0];
      const int gv = gpu_uv[uv_off + 1], rv = ref_uv[uv_off + 1];
      max_y_diff = std::max(max_y_diff, std::abs(gy - ry));
      max_u_diff = std::max(max_u_diff, std::abs(gu - ru));
      max_v_diff = std::max(max_v_diff, std::abs(gv - rv));
      if (gy != ry || gu != ru || gv != rv) {
        std::cout << "  NV12 color " << kColors[ci].name
                  << ": GPU=(" << gy << "," << gu << "," << gv << ")"
                  << " REF=(" << ry << "," << ru << "," << rv << ")\n";
      }
      CHECK(std::abs(gy - ry) <= 1 && std::abs(gu - ru) <= 1 &&
                std::abs(gv - rv) <= 1,
            "BGRA->NV12 shader matches libswscale within +/-1 on known colors");
    }
    gpu.shutdown();
    std::cout << "Stage 9.6.9.1 BGRA->NV12 shader test: PASS (max diff Y="
              << max_y_diff << " U=" << max_u_diff << " V=" << max_v_diff
              << ")\n";

    // 2. GPU vs CPU compositor parity (color FX, blur, crop, transform, alpha)
    {
      constexpr int32_t kPW = 320, kPH = 180;
      auto make_grad = [](int32_t w, int32_t h, uint8_t alpha) {
        auto f = std::make_shared<vexumi::BgraFrame>();
        f->width = w;
        f->height = h;
        f->pixels.resize(static_cast<size_t>(w) * h * 4);
        for (int32_t y = 0; y < h; ++y) {
          for (int32_t x = 0; x < w; ++x) {
            const size_t o = (static_cast<size_t>(y) * w + x) * 4;
            f->pixels[o + 0] = static_cast<uint8_t>((x * 255) / std::max(1, w - 1));
            f->pixels[o + 1] = static_cast<uint8_t>((y * 255) / std::max(1, h - 1));
            f->pixels[o + 2] = static_cast<uint8_t>(((x + y) * 127) / std::max(1, w + h - 2));
            f->pixels[o + 3] = alpha;
          }
        }
        return f;
      };
      vexumi::TimelineClip bg_clip;
      bg_clip.id = "bg";
      bg_clip.effects.brightness = 0.04;
      bg_clip.effects.contrast = 1.08;
      bg_clip.effects.saturation = 1.12;
      bg_clip.effects.blur_radius = 6.0;

      vexumi::TimelineClip fg_clip;
      fg_clip.id = "fg";
      fg_clip.crop = {0.1, 0.1, 0.1, 0.1};
      fg_clip.transform.pos_x = 0.15;
      fg_clip.transform.pos_y = -0.1;
      fg_clip.transform.scale_x = 0.5;
      fg_clip.transform.scale_y = 0.5;
      fg_clip.transform.rotation_deg = 5.0;
      fg_clip.transform.opacity = 0.75;

      std::vector<vexumi::ResolvedLayer> layers;
      layers.push_back(vexumi::ResolvedLayer{
          &bg_clip, make_grad(kPW, kPH, 255), 1.0, 0.95, bg_clip.transform});
      layers.push_back(vexumi::ResolvedLayer{
          &fg_clip, make_grad(160, 90, 220), 0.75, 1.0, fg_clip.transform});

      vexumi::CompositorCpu cpu_comp;
      std::vector<uint8_t> cpu_bgra;
      CHECK(cpu_comp.composite_layers(layers, kPW, kPH, cpu_bgra, 0xFF102030),
            "CPU composite parity frame");

      vexumi::GpuCompositorD3D11 gpu_comp;
      CHECK(gpu_comp.init_offscreen_export(kPW, kPH),
            "GPU init for parity frame");
      std::vector<uint8_t> gpu_bgra;
      CHECK(gpu_comp.composite_export_bgra(layers, 0xFF102030, gpu_bgra),
            "GPU composite parity frame");
      gpu_comp.shutdown();

      CHECK(cpu_bgra.size() == gpu_bgra.size(), "GPU/CPU BGRA buffer sizes match");
      double sum_abs = 0.0;
      int over_2 = 0;
      const size_t total_px = static_cast<size_t>(kPW) * kPH;
      for (size_t i = 0; i < total_px; ++i) {
        const int db = std::abs(int(gpu_bgra[i * 4 + 0]) - int(cpu_bgra[i * 4 + 0]));
        const int dg = std::abs(int(gpu_bgra[i * 4 + 1]) - int(cpu_bgra[i * 4 + 1]));
        const int dr = std::abs(int(gpu_bgra[i * 4 + 2]) - int(cpu_bgra[i * 4 + 2]));
        sum_abs += (db + dg + dr) / 3.0;
        if (db > 2 || dg > 2 || dr > 2) ++over_2;
      }
      const double mean_abs = sum_abs / static_cast<double>(total_px);
      const double pct_over_2 = (100.0 * over_2) / static_cast<double>(total_px);
      std::cout << "Stage 9.6.9.1 GPU/CPU composite parity: mean_abs=" << mean_abs
                << " pct(|diff|>2)=" << pct_over_2 << "%\n";
      CHECK(mean_abs < 0.6 && pct_over_2 < 1.0,
            "GPU compositor closely matches CPU compositor on FX+blur+crop+rot+alpha");

      // Also check full-HD text clip parity with fractional posY
      vexumi::TextRenderer tr;
      vexumi::TimelineClip txt_clip;
      txt_clip.id = "t_200";
      txt_clip.kind = vexumi::ClipKind::Text;
      txt_clip.transform.pos_y = -0.412;
      txt_clip.text.content = "200 Clips Benchmark";
      txt_clip.text.font_family = "Segoe UI";
      txt_clip.text.font_size = 60.0;
      txt_clip.text.color_argb = 0xFFFFFFFF;
      txt_clip.text.shadow_enabled = true;
      txt_clip.text.shadow_color_argb = 0xCC000000;
      txt_clip.text.shadow_offset_x = 2.0;
      txt_clip.text.shadow_offset_y = 3.0;
      txt_clip.text.stroke_enabled = true;
      txt_clip.text.stroke_color_argb = 0xFF101828;
      txt_clip.text.stroke_width = 2.5;
      txt_clip.text.animation = "fadeIn";
      auto txt_frame = tr.render(txt_clip.text, 1920, 1080, 1000000);
      CHECK(txt_frame != nullptr, "render 1080p text clip for parity test");
      std::vector<vexumi::ResolvedLayer> tlayers;
      tlayers.push_back(vexumi::ResolvedLayer{
          &txt_clip, txt_frame, 1.0, 1.0, txt_clip.transform});
      std::vector<uint8_t> tcpu, tgpu;
      CHECK(cpu_comp.composite_layers(tlayers, 1920, 1080, tcpu, 0xFF283C96),
            "CPU composite text parity");
      vexumi::GpuCompositorD3D11 tg;
      CHECK(tg.init_offscreen_export(1920, 1080) &&
                tg.composite_export_bgra(tlayers, 0xFF283C96, tgpu),
            "GPU composite text parity");
      tg.shutdown();
      int tmax = 0, tover2 = 0;
      for (size_t i = 0; i < 1920ULL * 1080ULL; ++i) {
        int db = std::abs(int(tgpu[i * 4 + 0]) - int(tcpu[i * 4 + 0]));
        int dg = std::abs(int(tgpu[i * 4 + 1]) - int(tcpu[i * 4 + 1]));
        int dr = std::abs(int(tgpu[i * 4 + 2]) - int(tcpu[i * 4 + 2]));
        int m = std::max({db, dg, dr});
        if (m > tmax) tmax = m;
        if (m > 2) ++tover2;
      }
      std::cout << "Stage 9.6.9.1 Text 1080p parity: max_diff=" << tmax
                << " count(|diff|>2)=" << tover2 << "\n";
    }

    // 3. Forced CPU fallback export & small-project GPU vs CPU export parity
    {
      const std::string gpu_mp4 = (tmp_dir / "parity_gpu.mp4").string();
      const std::string cpu_mp4 = (tmp_dir / "parity_cpu.mp4").string();
      std::remove(gpu_mp4.c_str());
      std::remove(cpu_mp4.c_str());

      auto run_one_export = [&](const std::string& path, bool force_cpu) -> bool {
        _putenv_s("VEXUMI_EXPORT_FORCE_CPU", force_cpu ? "1" : "0");
        nlohmann::json spec = {
            {"outputPath", path}, {"width", 640}, {"height", 360},
            {"fpsNum", 30}, {"fpsDen", 1}, {"videoBitrateKbps", 2500},
            {"audioBitrateKbps", 128}, {"preferredEncoder", "auto"},
            {"timeline", tl},
        };
        VexExportJob* j = vex_export_start(nullptr, spec.dump().c_str());
        if (!j) return false;
        VexExportStatus s{};
        for (int k = 0; k < 600; ++k) {
          vex_export_poll(j, &s);
          if (s.state >= 2) break;
          std::this_thread::sleep_for(std::chrono::milliseconds(25));
        }
        vex_export_destroy(j);
        _putenv_s("VEXUMI_EXPORT_FORCE_CPU", "");
        return s.state == 2;
      };

      CHECK(run_one_export(gpu_mp4, false), "GPU small-project export succeeds");
      CHECK(run_one_export(cpu_mp4, true), "Forced CPU fallback export succeeds");

      VexMediaInfo gi{}, ci{};
      CHECK(vex_probe_media(gpu_mp4.c_str(), &gi) &&
                vex_probe_media(cpu_mp4.c_str(), &ci),
            "probe GPU and CPU fallback exports");
      CHECK(gi.width == ci.width && gi.height == ci.height &&
                gi.has_video == 1 && ci.has_video == 1 &&
                gi.has_audio == 1 && ci.has_audio == 1 &&
                std::abs(gi.duration_us - ci.duration_us) <= 2000,
            "GPU and CPU fallback exports match dimensions and duration");
      CHECK(has_synced_streams(gpu_mp4) && has_synced_streams(cpu_mp4),
            "both GPU and CPU fallback exports keep A/V sync");
      std::remove(gpu_mp4.c_str());
      std::remove(cpu_mp4.c_str());
      std::cout << "Stage 9.6.9.1 CPU fallback & small-project parity test: PASS\n";
    }
  }

  // Stage 9.6.9.3: Shared D3D11VA device, device-loss SW fallback, decoder LRU,
  // TextRenderer byte-limited LRU, and vex_engine_release_project_resources.
  {
    // 1. Shared D3D11VA device across multiple overlapping decoders + release on clear
    {
      vexumi::MediaDecoderPool::set_hw_device_unavailable_for_test(false);
      vexumi::MediaDecoderPool hw_pool(true);
      const std::vector<std::string> overlap = {"c_ov1", "c_ov2"};
      auto d1 = hw_pool.get_video(src_mp4, false, "c_ov1", &overlap);
      auto d2 = hw_pool.get_video(src_mp4, false, "c_ov2", &overlap);
      CHECK(d1 && d2 && d1.get() != d2.get(),
            "overlapping clips allocate distinct decoder instances");
      if (d1->hw_active() && d2->hw_active()) {
        CHECK(d1->hw_device_ptr() != nullptr &&
                  d1->hw_device_ptr() == d2->hw_device_ptr(),
              "all HW decoders share one process-wide ID3D11Device");
        CHECK(d1->is_hw_multithread_protected(),
              "shared D3D11VA device has multithread protection enabled");
        CHECK(vexumi::MediaDecoderPool::has_live_shared_hw_device(),
              "shared D3D11VA device is live while decoders exist");
      }
      // Sequential non-overlapping clip reuses existing idle slot instead of growing pool
      d1.reset();
      d2.reset();
      const size_t before_seq = hw_pool.video_decoder_count();
      const std::vector<std::string> seq3 = {"c_seq3"};
      auto d3 = hw_pool.get_video(src_mp4, false, "c_seq3", &seq3);
      CHECK(d3 != nullptr, "sequential clip acquires decoder");
      CHECK(hw_pool.video_decoder_count() == before_seq,
            "sequential non-overlapping clip reuses existing slot");
      d3.reset();

      hw_pool.clear();
      CHECK(hw_pool.video_decoder_count() == 0, "pool clear drops all video decoders");
      CHECK(!vexumi::MediaDecoderPool::has_live_shared_hw_device(),
            "shared D3D11VA device is released once last decoder closes");
    }

    // 2. Fallback to software decode when shared D3D11VA device is unavailable or lost mid-stream
    {
      auto is_all_black = [](const vexumi::BgraFrame& frame) {
        const size_t n = frame.pixels.size();
        for (size_t i = 0; i + 3 < n; i += 4) {
          if (frame.pixels[i] > 4 || frame.pixels[i + 1] > 4 ||
              frame.pixels[i + 2] > 4) {
            return false;
          }
        }
        return true;
      };
      vexumi::MediaDecoderPool::set_hw_device_unavailable_for_test(true);
      {
        vexumi::VideoSourceDecoder sw_fb(src_mp4, false, true);
        CHECK(sw_fb.is_open() && !sw_fb.hw_active(),
              "decoder falls back to SW when shared D3D11VA device unavailable");
        auto f = sw_fb.decode_frame_at(100000, nullptr);
        CHECK(f && !f->pixels.empty() && !is_all_black(*f),
              "SW fallback decodes non-black frame");
      }
      vexumi::MediaDecoderPool::set_hw_device_unavailable_for_test(false);

      // Mid-stream device loss simulation
      {
        vexumi::VideoSourceDecoder mid_dec(src_mp4, false, true);
        CHECK(mid_dec.is_open(), "mid-stream loss test decoder opens");
        auto f0 = mid_dec.decode_frame_at(0, nullptr);
        CHECK(f0 && !is_all_black(*f0), "initial HW frame is non-black");
        vexumi::MediaDecoderPool::set_hw_device_unavailable_for_test(true);
        auto f1 = mid_dec.decode_frame_at(300000, nullptr);
        CHECK(f1 && !is_all_black(*f1),
              "mid-stream device loss falls back to SW without black frame");
        CHECK(!mid_dec.hw_active(),
              "decoder switched to software mode after simulated device loss");
      }
      vexumi::MediaDecoderPool::set_hw_device_unavailable_for_test(false);
    }

    // 3. LRU count limit and idle-time eviction
    {
      vexumi::MediaDecoderPool lru_pool(false, /*max_video=*/2, /*max_audio=*/2,
                                        std::chrono::milliseconds(40));
      const std::vector<std::string> ov3 = {"lru_1", "lru_2", "lru_3"};
      auto a = lru_pool.get_video(src_mp4, false, "lru_1", &ov3);
      auto b = lru_pool.get_video(src_mp4, false, "lru_2", &ov3);
      CHECK(a && b, "open first two LRU decoders");
      a.reset();
      b.reset();
      auto c = lru_pool.get_video(src_mp4, false, "lru_3", nullptr);
      CHECK(c != nullptr, "open third decoder");
      c.reset();
      CHECK(lru_pool.video_decoder_count() <= 2,
            "LRU pool enforces max_video_decoders count limit");

      std::this_thread::sleep_for(std::chrono::milliseconds(60));
      lru_pool.evict_idle(std::chrono::steady_clock::now(),
                          /*keep_most_recent=*/true);
      CHECK(lru_pool.video_decoder_count() == 1,
            "idle eviction with keep_most_recent preserves hot active decoder");
      lru_pool.evict_idle(std::chrono::steady_clock::now(),
                          /*keep_most_recent=*/false);
      CHECK(lru_pool.video_decoder_count() == 0,
            "idle eviction frees all expired decoders");
    }

    // 4. TextRenderer byte-limited LRU
    {
      vexumi::TextRenderer tr(16ULL * 1024 * 1024);  // 16 MiB
      vexumi::ClipTextData td{};
      td.content = "LRU FadeIn Text";
      td.font_family = "Segoe UI";
      td.font_size = 54.0;
      td.animation = "fadeIn";
      for (int step = 0; step <= 16; ++step) {
        auto frame = tr.render(td, 1920, 1080, static_cast<int64_t>(step) * 17000);
        CHECK(frame != nullptr, "TextRenderer renders fadeIn step");
      }
      CHECK(tr.current_bytes() <= 16ULL * 1024 * 1024,
            "TextRenderer stays within byte budget");
      CHECK(tr.entry_count() <= 2,
            "TextRenderer evicts older 1080p frames under 16 MiB budget");
      auto h1 = tr.render(td, 1920, 1080, 300000);
      auto h2 = tr.render(td, 1920, 1080, 350000);
      CHECK(h1 && h2 && h1.get() == h2.get(),
            "TextRenderer reuses cached settled frame across frames");
      tr.clear_cache();
      CHECK(tr.current_bytes() == 0 && tr.entry_count() == 0,
            "TextRenderer clear_cache resets bytes and entries");
    }

    // 5. vex_engine_release_project_resources releases state and allows clean reopen
    {
      VexEngine* rel_eng = vex_engine_create(320, 180, 128);
      CHECK(rel_eng != nullptr, "create engine for release test");
      CHECK(vex_engine_sync_timeline_json(rel_eng, tl.dump().c_str()),
            "sync timeline before release");
      std::vector<uint8_t> px1(320 * 180 * 4);
      CHECK(vex_engine_render_frame_bgra(rel_eng, 200000, 320, 180, px1.data()),
            "render frame before release");

      vex_engine_release_project_resources(rel_eng);
      VexPlaybackState st{};
      vex_engine_get_playback_state(rel_eng, &st);
      CHECK(st.timeline_duration_us == 0 && st.position_us == 0 &&
                st.is_playing == 0 && st.hw_decode_active == 0 &&
                st.preview_width == 64 && st.preview_height == 64,
            "release_project_resources resets timeline, state, and preview size");
      CHECK(!vexumi::MediaDecoderPool::has_live_shared_hw_device(),
            "release_project_resources frees shared D3D11VA device");

      // Reopen a project on the same engine instance
      vex_engine_set_preview_size(rel_eng, 320, 180);
      CHECK(vex_engine_sync_timeline_json(rel_eng, tl.dump().c_str()),
            "resync timeline after release");
      std::vector<uint8_t> px2(320 * 180 * 4);
      CHECK(vex_engine_render_frame_bgra(rel_eng, 200000, 320, 180, px2.data()),
            "render frame cleanly after reopen");
      CHECK(px1 == px2, "reopened project renders identical frame");
      vex_engine_destroy(rel_eng);
    }

    std::cout << "Stage 9.6.9.3 shared D3D11VA, LRU, TextRenderer & release tests: PASS\n";
  }
#endif

  std::remove(src_mp4.c_str());
  std::remove(proxy_mp4.c_str());
  std::remove(thumb_png.c_str());
  std::remove(out_mp4.c_str());
  std::cout << "ALL C++ ENGINE TESTS PASSED!\n";
  return 0;
}
