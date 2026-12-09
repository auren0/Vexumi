#pragma once

#include <cstdint>
#include <vector>

#include "media_decoder.hpp"
#include "timeline_model.hpp"

namespace vexumi {

class AudioMixer {
 public:
  static constexpr int32_t kSampleRate = 48000;
  static constexpr int32_t kChannels = 2;

  void reset_gain() { ramp_gain_ = -1.0f; }

  bool mix_block(const TimelineSnapshot& snapshot,
                 int64_t start_us,
                 int32_t sample_count,
                 MediaDecoderPool& decoder_pool,
                 float* out_interleaved,
                 float monitor_gain = 1.0f,
                 bool smooth_gain = false);

 private:
  float ramp_gain_ = -1.0f;
  float target_gain_ = 1.0f;
  float gain_step_ = 0.0f;
  int32_t ramp_remaining_ = 0;
};

}  // namespace vexumi
