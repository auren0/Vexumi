#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>

#include "rational_time.hpp"

namespace vexumi {

struct PlaybackGridStep {
  int64_t frame_index = 0;
  int64_t target_us = 0;
  int64_t deadline_wall_us = 0;
  int64_t skipped_frames = 0;
  bool reached_end = false;
};

// Deterministic frame-grid pacer anchored to monotonic wall time and softly
// phase-locked to the audio clock. Produces exact grid timestamps
// (frame_index_to_us) and absolute wall-clock deadlines so timer oversleep
// never accumulates into FPS drift.
class PlaybackFrameGrid {
 public:
  static constexpr int64_t kAudioSnapThresholdUs = 50000;  // 50 ms
  static constexpr int64_t kAudioPllDivisor = 16;

  void reset(int64_t start_pos_us,
             int32_t fps_num,
             int32_t fps_den,
             int64_t now_wall_us) {
    fps_num_ = std::max<int32_t>(1, fps_num);
    fps_den_ = std::max<int32_t>(1, fps_den);
    const int64_t clamped_start = std::max<int64_t>(0, start_pos_us);
    next_frame_index_ = us_to_frame_index(clamped_start, fps_num_, fps_den_);
    anchor_media_us_ = clamped_start;
    anchor_wall_us_ = now_wall_us;
    last_drift_ms_ = 0.0;
    active_ = true;
  }

  void stop() { active_ = false; }

  bool active() const { return active_; }
  int32_t fps_num() const { return fps_num_; }
  int32_t fps_den() const { return fps_den_; }
  int64_t next_frame_index() const { return next_frame_index_; }
  double last_drift_ms() const { return last_drift_ms_; }

  int64_t media_time_at(int64_t now_wall_us) const {
    const int64_t elapsed = std::max<int64_t>(0, now_wall_us - anchor_wall_us_);
    return std::max<int64_t>(0, anchor_media_us_ + elapsed);
  }

  int64_t wall_deadline_for_media(int64_t media_us) const {
    return anchor_wall_us_ + (media_us - anchor_media_us_);
  }

  void sync_audio_clock(int64_t audio_media_us, int64_t sample_wall_us) {
    if (!active_) return;
    const int64_t predicted_us =
        anchor_media_us_ + (sample_wall_us - anchor_wall_us_);
    const int64_t err_us = audio_media_us - predicted_us;
    last_drift_ms_ = static_cast<double>(err_us) / 1000.0;
    if (std::abs(err_us) > kAudioSnapThresholdUs) {
      anchor_media_us_ = std::max<int64_t>(0, audio_media_us);
      anchor_wall_us_ = sample_wall_us;
    } else {
      // Gentle PLL keeps video locked to the 48 kHz DAC while filtering
      // sub-millisecond WASAPI callback scheduling jitter.
      anchor_media_us_ =
          std::max<int64_t>(0, anchor_media_us_ + (err_us / kAudioPllDivisor));
    }
  }

  PlaybackGridStep plan_next_frame(int64_t now_wall_us,
                                   int64_t timeline_duration_us) const {
    PlaybackGridStep step{};
    const int64_t idx = next_frame_index_;
    const int64_t target_us = frame_index_to_us(idx, fps_num_, fps_den_);

    if (timeline_duration_us > 0 && target_us >= timeline_duration_us) {
      step.frame_index = idx;
      step.target_us = timeline_duration_us;
      step.deadline_wall_us = wall_deadline_for_media(timeline_duration_us);
      step.reached_end = true;
      return step;
    }

    const int64_t next_target_us =
        frame_index_to_us(idx + 1, fps_num_, fps_den_);
    const int64_t frame_period_us =
        std::max<int64_t>(1000, next_target_us - target_us);
    const int64_t deadline_wall_us = wall_deadline_for_media(target_us);

    if (now_wall_us > deadline_wall_us + frame_period_us) {
      const int64_t media_now_us = media_time_at(now_wall_us);
      if (timeline_duration_us > 0 && media_now_us >= timeline_duration_us) {
        step.frame_index =
            us_to_frame_index(timeline_duration_us, fps_num_, fps_den_);
        step.target_us = timeline_duration_us;
        step.deadline_wall_us = now_wall_us;
        step.skipped_frames = std::max<int64_t>(0, step.frame_index - idx);
        step.reached_end = true;
        return step;
      }

      // Catch up to the latest grid frame whose media timestamp <= media_now_us.
      int64_t catchup = us_to_frame_index(media_now_us, fps_num_, fps_den_);
      while (catchup > idx + 1 &&
             frame_index_to_us(catchup, fps_num_, fps_den_) > media_now_us) {
        --catchup;
      }
      if (catchup <= idx) {
        catchup = idx + 1;
      }
      const int64_t catchup_us =
          frame_index_to_us(catchup, fps_num_, fps_den_);
      if (timeline_duration_us > 0 && catchup_us >= timeline_duration_us) {
        step.frame_index = catchup;
        step.target_us = timeline_duration_us;
        step.deadline_wall_us = wall_deadline_for_media(timeline_duration_us);
        step.skipped_frames = std::max<int64_t>(0, catchup - idx);
        step.reached_end = true;
        return step;
      }
      step.frame_index = catchup;
      step.target_us = catchup_us;
      step.deadline_wall_us = wall_deadline_for_media(catchup_us);
      step.skipped_frames = catchup - idx;
      step.reached_end = false;
      return step;
    }

    step.frame_index = idx;
    step.target_us = target_us;
    step.deadline_wall_us = deadline_wall_us;
    step.skipped_frames = 0;
    step.reached_end = false;
    return step;
  }

  void commit_frame(int64_t presented_frame_index) {
    next_frame_index_ = std::max(next_frame_index_, presented_frame_index + 1);
  }

 private:
  int32_t fps_num_ = 30;
  int32_t fps_den_ = 1;
  int64_t next_frame_index_ = 0;
  int64_t anchor_media_us_ = 0;
  int64_t anchor_wall_us_ = 0;
  double last_drift_ms_ = 0.0;
  bool active_ = false;
};

}  // namespace vexumi
