#include <algorithm>
#include <cmath>
#include <cstdint>
#include <memory>
#include <vector>

#include "media_decoder.hpp"
#include "vexumi_engine.h"

namespace {

constexpr int32_t kThumbW = 32;
constexpr int32_t kThumbH = 18;

std::vector<float> downsample_gray(const vexumi::BgraFrame& frame) {
  std::vector<float> out(static_cast<size_t>(kThumbW) * kThumbH, 0.0f);
  if (frame.width <= 0 || frame.height <= 0 || frame.pixels.empty()) return out;
  for (int32_t ty = 0; ty < kThumbH; ++ty) {
    const int32_t y0 = (ty * frame.height) / kThumbH;
    const int32_t y1 = std::max(y0 + 1, ((ty + 1) * frame.height) / kThumbH);
    for (int32_t tx = 0; tx < kThumbW; ++tx) {
      const int32_t x0 = (tx * frame.width) / kThumbW;
      const int32_t x1 = std::max(x0 + 1, ((tx + 1) * frame.width) / kThumbW);
      double sum = 0.0;
      int64_t count = 0;
      for (int32_t y = y0; y < y1; ++y) {
        const uint8_t* row = frame.pixels.data() +
                             static_cast<size_t>(y) * frame.width * 4;
        for (int32_t x = x0; x < x1; ++x) {
          const uint8_t* px = row + static_cast<size_t>(x) * 4;
          // Rec. 601 luma from BGRA
          sum += 0.114 * px[0] + 0.587 * px[1] + 0.299 * px[2];
          ++count;
        }
      }
      out[static_cast<size_t>(ty) * kThumbW + tx] =
          count > 0 ? static_cast<float>(sum / count) : 0.0f;
    }
  }
  return out;
}

}  // namespace

extern "C" VEXUMI_API int32_t vex_analyze_scene_changes(const char* file_path,
                                                        int32_t sample_count,
                                                        float* out_scores,
                                                        int32_t max_samples) {
  if (!file_path || !out_scores || max_samples <= 0) return -1;
  const int32_t count = std::clamp(sample_count, 2, max_samples);
  vexumi::VideoSourceDecoder decoder(file_path, false, false);
  if (!decoder.is_open()) return -1;
  const int64_t duration = decoder.duration_us();
  if (duration <= 0) return -1;

  std::vector<float> previous;
  int32_t written = 0;
  for (int32_t i = 0; i < count; ++i) {
    const int64_t target = (duration * i) / (count - 1);
    auto frame = decoder.decode_frame_at(target, nullptr);
    if (!frame || frame->pixels.empty()) {
      out_scores[i] = previous.empty() ? 0.0f : out_scores[i - 1];
      ++written;
      continue;
    }
    auto current = downsample_gray(*frame);
    float score = 0.0f;
    if (!previous.empty()) {
      double diff = 0.0;
      for (size_t k = 0; k < current.size(); ++k) {
        diff += std::abs(static_cast<double>(current[k]) - previous[k]);
      }
      const double mean = diff / static_cast<double>(current.size());
      score = static_cast<float>(std::clamp(mean / 48.0, 0.0, 1.0));
    }
    out_scores[i] = score;
    previous = std::move(current);
    ++written;
  }
  return written;
}
