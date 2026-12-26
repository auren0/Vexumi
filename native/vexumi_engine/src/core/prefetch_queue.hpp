#pragma once

#include <algorithm>
#include <atomic>
#include <condition_variable>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <mutex>
#include <utility>

namespace vexumi {

// Thread-safe bounded look-ahead queue for playback frame prefetching.
// Strictly caps buffered frames to `capacity_` so RAM stays bounded.
template <typename T>
class BoundedPrefetchQueue {
 public:
  struct Entry {
    uint64_t epoch = 0;
    int64_t frame_index = 0;
    int64_t target_us = 0;
    T payload{};
  };

  explicit BoundedPrefetchQueue(size_t capacity = 4)
      : capacity_(std::max<size_t>(1, capacity)) {}

  size_t capacity() const { return capacity_; }

  uint64_t current_epoch() const {
    return epoch_.load(std::memory_order_acquire);
  }

  size_t size() const {
    std::lock_guard<std::mutex> lock(mu_);
    return queue_.size();
  }

  uint64_t start_session(int64_t start_frame) {
    uint64_t new_epoch = 0;
    {
      std::lock_guard<std::mutex> lock(mu_);
      new_epoch = epoch_.fetch_add(1, std::memory_order_acq_rel) + 1;
      queue_.clear();
      active_ = true;
      session_eof_ = false;
      next_decode_frame_ = std::max<int64_t>(0, start_frame);
      min_needed_frame_ = next_decode_frame_;
    }
    not_full_cv_.notify_all();
    not_empty_cv_.notify_all();
    return new_epoch;
  }

  void stop_session() {
    {
      std::lock_guard<std::mutex> lock(mu_);
      epoch_.fetch_add(1, std::memory_order_acq_rel);
      queue_.clear();
      active_ = false;
      session_eof_ = false;
    }
    not_full_cv_.notify_all();
    not_empty_cv_.notify_all();
  }

  void shutdown() {
    {
      std::lock_guard<std::mutex> lock(mu_);
      closed_ = true;
      active_ = false;
      session_eof_ = false;
      epoch_.fetch_add(1, std::memory_order_acq_rel);
      queue_.clear();
    }
    not_full_cv_.notify_all();
    not_empty_cv_.notify_all();
  }

  void notify_waiters() {
    not_full_cv_.notify_all();
    not_empty_cv_.notify_all();
  }

  void advance_min_frame(uint64_t epoch, int64_t min_frame) {
    bool freed = false;
    {
      std::lock_guard<std::mutex> lock(mu_);
      if (closed_ || !active_ || epoch != epoch_) return;
      if (min_frame > min_needed_frame_) {
        min_needed_frame_ = min_frame;
      }
      if (min_frame > next_decode_frame_) {
        next_decode_frame_ = min_frame;
      }
      while (!queue_.empty() && queue_.front().frame_index < min_needed_frame_) {
        queue_.pop_front();
        freed = true;
      }
    }
    if (freed) {
      not_full_cv_.notify_all();
    }
  }

  void mark_eof(uint64_t epoch) {
    {
      std::lock_guard<std::mutex> lock(mu_);
      if (closed_ || !active_ || epoch != epoch_) return;
      session_eof_ = true;
    }
    not_empty_cv_.notify_all();
  }

  // Producer waits until a slot is available in the active session.
  // Returns false only when shutdown() has been called.
  bool wait_next_job(uint64_t& out_epoch, int64_t& out_frame_index) {
    std::unique_lock<std::mutex> lock(mu_);
    not_full_cv_.wait(lock, [this]() {
      return closed_ ||
             (active_ && !session_eof_ && queue_.size() < capacity_);
    });
    if (closed_) return false;
    out_epoch = epoch_;
    out_frame_index = next_decode_frame_++;
    return true;
  }

  // Producer pushes a decoded frame. Returns false if the session moved on or
  // the consumer already jumped past this frame.
  bool push(uint64_t epoch, int64_t frame_index, int64_t target_us, T payload) {
    {
      std::lock_guard<std::mutex> lock(mu_);
      if (closed_ || !active_ || epoch != epoch_ ||
          frame_index < min_needed_frame_) {
        return false;
      }
      if (queue_.size() >= capacity_) {
        // Safety cap: keep the newest frame within the bounded budget.
        queue_.pop_front();
      }
      queue_.push_back(Entry{epoch, frame_index, target_us, std::move(payload)});
    }
    not_empty_cv_.notify_all();
    return true;
  }

  // Consumer pops the entry for `frame_index` (or the next available frame
  // >= `frame_index`), discarding older entries and waking the producer.
  template <typename AbortPred>
  bool pop_for_frame(uint64_t epoch,
                     int64_t frame_index,
                     Entry& out_entry,
                     AbortPred&& abort_pred) {
    std::unique_lock<std::mutex> lock(mu_);
    for (;;) {
      if (closed_ || !active_ || epoch != epoch_ || abort_pred()) {
        return false;
      }
      bool freed = false;
      if (frame_index > min_needed_frame_) {
        min_needed_frame_ = frame_index;
      }
      if (frame_index > next_decode_frame_) {
        next_decode_frame_ = frame_index;
        freed = true;
      }
      while (!queue_.empty() && queue_.front().frame_index < frame_index) {
        queue_.pop_front();
        freed = true;
      }
      if (freed) {
        not_full_cv_.notify_all();
      }
      if (!queue_.empty() && queue_.front().frame_index >= frame_index) {
        out_entry = std::move(queue_.front());
        queue_.pop_front();
        lock.unlock();
        not_full_cv_.notify_all();
        return true;
      }
      if (session_eof_) {
        return false;
      }
      not_empty_cv_.wait(lock, [this, epoch, frame_index, &abort_pred]() {
        return closed_ || !active_ || epoch != epoch_ || abort_pred() ||
               session_eof_ ||
               (!queue_.empty() && queue_.front().frame_index >= frame_index);
      });
    }
  }

 private:
  const size_t capacity_;
  mutable std::mutex mu_;
  std::condition_variable not_empty_cv_;
  std::condition_variable not_full_cv_;
  std::deque<Entry> queue_;
  std::atomic<uint64_t> epoch_{0};
  int64_t next_decode_frame_ = 0;
  int64_t min_needed_frame_ = 0;
  bool active_ = false;
  bool session_eof_ = false;
  bool closed_ = false;
};

}  // namespace vexumi
