#include "audio_mixer.hpp"

#include <algorithm>
#include <cmath>
#include <unordered_map>

namespace vexumi {

bool AudioMixer::mix_block(const TimelineSnapshot& snapshot,
                           int64_t start_us,
                           int32_t sample_count,
                           MediaDecoderPool& decoder_pool,
                           float* out_interleaved,
                           float monitor_gain,
                           bool smooth_gain) {
  if (!out_interleaved || sample_count <= 0) return false;
  std::fill(out_interleaved, out_interleaved + sample_count * kChannels, 0.0f);

  const int64_t block_dur_us =
      (static_cast<int64_t>(sample_count) * 1000000LL) / kSampleRate;
  const int64_t end_us = start_us + block_dur_us;

  std::unordered_map<std::string, const TimelineTrack*> track_map;
  for (const auto& t : snapshot.tracks) {
    track_map[t.id] = &t;
  }

  std::vector<std::string> active_block_clip_ids;
  for (const auto& clip : snapshot.clips) {
    if (clip.video_only) continue;
    if (clip.kind != ClipKind::Audio && clip.kind != ClipKind::Video) continue;
    const int64_t clip_end = clip.timeline_end_us();
    if (clip_end <= start_us || clip.timeline_start_us >= end_us) continue;
    if (!clip.id.empty()) active_block_clip_ids.push_back(clip.id);
  }

  std::vector<float> clip_buf(static_cast<size_t>(sample_count) * kChannels);
  bool any_audio = false;

  for (const auto& clip : snapshot.clips) {
    if (clip.video_only) continue;
    if (clip.kind != ClipKind::Audio && clip.kind != ClipKind::Video) continue;
    const std::string& audio_path =
        clip.audio_source_path.empty() ? clip.source_path : clip.audio_source_path;
    if (audio_path.empty()) continue;

    auto tr_it = track_map.find(clip.track_id);
    if (tr_it != track_map.end()) {
      const TimelineTrack* tr = tr_it->second;
      if (tr->muted || tr->hidden) continue;
    }

    const int64_t clip_end = clip.timeline_end_us();
    if (clip_end <= start_us || clip.timeline_start_us >= end_us) continue;

    auto dec =
        decoder_pool.get_audio(audio_path, clip.id, &active_block_clip_ids);
    if (!dec) continue;

    const double track_vol =
        (tr_it != track_map.end()) ? tr_it->second->volume : 1.0;
    const double base_gain = clip.volume * track_vol;
    if (base_gain <= 0.0001) continue;

    // Sample offset range within this output block
    const int64_t ov_start_us = std::max(start_us, clip.timeline_start_us);
    const int64_t ov_end_us = std::min(end_us, clip_end);
    int32_t out_offset_samples = static_cast<int32_t>(
        ((ov_start_us - start_us) * kSampleRate) / 1000000LL);
    int32_t out_count_samples = static_cast<int32_t>(
        ((ov_end_us - ov_start_us) * kSampleRate) / 1000000LL);
    out_offset_samples = std::clamp(out_offset_samples, 0, sample_count);
    out_count_samples =
        std::clamp(out_count_samples, 0, sample_count - out_offset_samples);
    if (out_count_samples <= 0) continue;

    const int64_t local_start_us = ov_start_us - clip.timeline_start_us;
    const int64_t src_start_us =
        clip.source_in_us +
        static_cast<int64_t>(std::llround(local_start_us * clip.speed));

    if (!dec->read_stereo_f32(src_start_us, out_count_samples, clip.speed,
                              clip_buf.data())) {
      continue;
    }

    any_audio = true;
    for (int32_t i = 0; i < out_count_samples; ++i) {
      const int64_t sample_t_us =
          local_start_us + (static_cast<int64_t>(i) * 1000000LL) / kSampleRate;
      double env = 1.0;
      if (clip.fade_in_us > 0 && sample_t_us < clip.fade_in_us) {
        env = std::min(env, static_cast<double>(sample_t_us) /
                                static_cast<double>(clip.fade_in_us));
      }
      const int64_t rem_us = clip.duration_us - sample_t_us;
      if (clip.fade_out_us > 0 && rem_us < clip.fade_out_us) {
        env = std::min(env, std::max(0.0, static_cast<double>(rem_us) /
                                              static_cast<double>(clip.fade_out_us)));
      }
      const float g = static_cast<float>(base_gain * std::clamp(env, 0.0, 1.0));
      const int32_t dst_i = out_offset_samples + i;
      out_interleaved[dst_i * 2] += clip_buf[i * 2] * g;
      out_interleaved[dst_i * 2 + 1] += clip_buf[i * 2 + 1] * g;
    }
  }

  const float target = std::clamp(snapshot.master_gain, 0.0f, 1.0f) *
                       std::clamp(monitor_gain, 0.0f, 1.0f);
  const float finite_target = std::isfinite(target) ? target : 0.0f;
  if (smooth_gain) {
    if (ramp_gain_ < 0.0f) {
      ramp_gain_ = finite_target;
      target_gain_ = finite_target;
      ramp_remaining_ = 0;
    } else if (finite_target != target_gain_) {
      target_gain_ = finite_target;
      ramp_remaining_ = kSampleRate / 200;  // Five milliseconds.
      gain_step_ = (target_gain_ - ramp_gain_) / ramp_remaining_;
    }
  }

  if (any_audio || smooth_gain) {
    // Soft limiting to prevent harsh digital clipping on multi-track overlap
    for (int32_t frame = 0; frame < sample_count; ++frame) {
      if (smooth_gain && ramp_remaining_ > 0) {
        ramp_gain_ += gain_step_;
        if (--ramp_remaining_ == 0) ramp_gain_ = target_gain_;
      }
      const float gain = smooth_gain ? ramp_gain_ : finite_target;
      for (int32_t ch = 0; ch < kChannels; ++ch) {
        float& sample = out_interleaved[frame * kChannels + ch];
        if (!std::isfinite(sample)) sample = 0.0f;
        if (sample > 0.95f || sample < -0.95f) sample = std::tanh(sample);
        sample *= gain;
      }
    }
  }

  return any_audio;
}

}  // namespace vexumi
