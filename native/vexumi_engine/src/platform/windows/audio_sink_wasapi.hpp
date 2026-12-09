#pragma once

#include <atomic>
#include <cstdint>
#include <functional>
#include <thread>

namespace vexumi {

class AudioSinkWasapi {
 public:
  using PullSamplesFn = std::function<void(float* out_interleaved,
                                           int32_t frame_count)>;

  AudioSinkWasapi() = default;
  ~AudioSinkWasapi();

  bool start(PullSamplesFn pull_cb);
  void stop();
  bool is_running() const { return running_.load(); }
  int64_t frames_written() const { return frames_written_.load(); }

 private:
  void thread_main();

  PullSamplesFn pull_cb_;
  std::atomic<bool> running_{false};
  std::atomic<bool> stop_requested_{false};
  std::atomic<int64_t> frames_written_{0};
  std::thread worker_;
};

}  // namespace vexumi
