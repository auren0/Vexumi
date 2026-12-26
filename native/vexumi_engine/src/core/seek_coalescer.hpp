#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>

namespace vexumi {

struct SeekRenderJob {
  uint64_t generation = 0;
  int64_t target_us = 0;
  bool fast_scrub = false;
  bool has_work = false;
};

// Last-wins seek coalescer for smooth scrubbing without discarding finished
// frames. Guarantees:
// 1) A completed render is never discarded solely because a newer seek arrived;
//    it is published first, and then the latest pending target is rendered.
// 2) Rapid bursts of seeks coalesce directly to the newest target, optionally
//    using fast approximate preview while dragging and always settling to an
//    exact frame once seeking pauses or stops.
// 3) Long decodes for superseded distant targets can abort early so release-to-
//    final-frame latency stays bounded.
class SeekCoalescer {
 public:
  static constexpr int64_t kFastBurstWindowUs = 60000;   // 60 ms
  static constexpr int64_t kAbortMinElapsedUs = 20000;   // 20 ms
  static constexpr int64_t kAbortHardElapsedUs = 60000;  // 60 ms
  static constexpr int64_t kAbortDistanceUs = 150000;    // 150 ms
  static constexpr int64_t kStarvationGuardUs = 100000;  // 100 ms

  void reset(int64_t pos_us = 0) {
    latest_gen_ = 0;
    latest_target_us_ = std::max<int64_t>(0, pos_us);
    last_request_wall_us_ = 0;
    rendered_gen_ = 0;
    rendered_target_us_ = latest_target_us_;
    rendered_exact_ = true;
    last_publish_wall_us_ = 0;
  }

  uint64_t request_seek(int64_t target_us, int64_t now_wall_us) {
    ++latest_gen_;
    latest_target_us_ = std::max<int64_t>(0, target_us);
    last_request_wall_us_ = now_wall_us;
    return latest_gen_;
  }

  bool has_pending_work() const {
    return (latest_gen_ != rendered_gen_) || !rendered_exact_;
  }

  uint64_t latest_generation() const { return latest_gen_; }
  int64_t latest_target_us() const { return latest_target_us_; }
  uint64_t rendered_generation() const { return rendered_gen_; }
  int64_t rendered_target_us() const { return rendered_target_us_; }
  bool rendered_exact() const { return rendered_exact_; }

  SeekRenderJob begin_render(int64_t now_wall_us) const {
    SeekRenderJob job{};
    job.generation = latest_gen_;
    job.target_us = latest_target_us_;
    if (!has_pending_work()) {
      job.has_work = false;
      return job;
    }
    job.has_work = true;
    const bool coalesced_burst = (latest_gen_ - rendered_gen_) >= 2;
    const bool recent_input =
        last_request_wall_us_ > 0 &&
        (now_wall_us - last_request_wall_us_) <= kFastBurstWindowUs;
    job.fast_scrub = coalesced_burst && recent_input;
    return job;
  }

  bool should_abort_decode(uint64_t job_gen,
                           int64_t job_target_us,
                           int64_t job_start_wall_us,
                           int64_t now_wall_us) const {
    if (latest_gen_ == job_gen) return false;
    const int64_t delta_us = std::abs(latest_target_us_ - job_target_us);
    if (delta_us == 0) return false;
    const int64_t elapsed_us =
        std::max<int64_t>(0, now_wall_us - job_start_wall_us);
    if (elapsed_us < kAbortMinElapsedUs) return false;

    const int64_t since_publish_us =
        last_publish_wall_us_ > 0
            ? std::max<int64_t>(0, now_wall_us - last_publish_wall_us_)
            : elapsed_us;
    if (since_publish_us >= kStarvationGuardUs &&
        elapsed_us < kAbortHardElapsedUs * 2) {
      return false;
    }

    return delta_us >= kAbortDistanceUs || elapsed_us >= kAbortHardElapsedUs;
  }

  bool finish_render(uint64_t job_gen,
                     int64_t job_target_us,
                     bool exact,
                     bool published,
                     int64_t now_wall_us) {
    if (published) {
      if (job_gen >= rendered_gen_) {
        rendered_gen_ = job_gen;
        rendered_target_us_ = job_target_us;
        rendered_exact_ = exact;
      }
      last_publish_wall_us_ = now_wall_us;
    }
    return has_pending_work();
  }

 private:
  uint64_t latest_gen_ = 0;
  int64_t latest_target_us_ = 0;
  int64_t last_request_wall_us_ = 0;
  uint64_t rendered_gen_ = 0;
  int64_t rendered_target_us_ = 0;
  bool rendered_exact_ = true;
  int64_t last_publish_wall_us_ = 0;
};

}  // namespace vexumi
