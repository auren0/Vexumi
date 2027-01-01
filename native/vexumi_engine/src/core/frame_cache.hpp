#pragma once

#include <cstdint>
#include <list>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

namespace vexumi {

struct BgraFrame {
  int32_t width = 0;
  int32_t height = 0;
  int64_t pts_us = 0;
  std::vector<uint8_t> pixels;  // tightly packed width * height * 4 (BGRA)

  size_t byte_size() const { return pixels.size(); }
};

class FrameCache {
 public:
  explicit FrameCache(size_t max_bytes)
      : max_bytes_(max_bytes < (16ULL * 1024 * 1024) ? (16ULL * 1024 * 1024)
                                                     : max_bytes) {}

  void clear() {
    std::lock_guard<std::mutex> lock(mu_);
    lru_.clear();
    map_.clear();
    current_bytes_ = 0;
  }

  void set_budget_bytes(size_t max_bytes) {
    std::lock_guard<std::mutex> lock(mu_);
    max_bytes_ = max_bytes < (16ULL * 1024 * 1024) ? (16ULL * 1024 * 1024)
                                                   : max_bytes;
    evict_if_needed();
  }

  size_t current_bytes() {
    std::lock_guard<std::mutex> lock(mu_);
    return current_bytes_;
  }

  size_t entry_count() {
    std::lock_guard<std::mutex> lock(mu_);
    return lru_.size();
  }

  std::shared_ptr<const BgraFrame> find_nearest(const std::string& path,
                                                int64_t target_us,
                                                int64_t max_delta_us,
                                                int32_t req_width = 0,
                                                int32_t req_height = 0) {
    std::lock_guard<std::mutex> lock(mu_);
    EntryIt best_it = lru_.end();
    int64_t best_diff = max_delta_us + 1;
    for (auto it = lru_.begin(); it != lru_.end(); ++it) {
      if (it->path != path) continue;
      if (req_width > 0 && req_height > 0 &&
          (it->frame->width != req_width || it->frame->height != req_height)) {
        continue;
      }
      int64_t diff = std::abs(it->frame->pts_us - target_us);
      if (diff <= max_delta_us && diff < best_diff) {
        best_diff = diff;
        best_it = it;
      }
    }
    if (best_it == lru_.end()) return nullptr;
    lru_.splice(lru_.begin(), lru_, best_it);
    return best_it->frame;
  }

  void put(const std::string& path,
           int64_t bucket_key_us,
           std::shared_ptr<const BgraFrame> frame) {
    if (!frame || frame->pixels.empty()) return;
    std::lock_guard<std::mutex> lock(mu_);
    Key key{path, bucket_key_us, frame->width, frame->height};
    auto existing = map_.find(key);
    if (existing != map_.end()) {
      current_bytes_ -= existing->second->frame->byte_size();
      lru_.erase(existing->second);
      map_.erase(existing);
    }
    lru_.push_front(CacheEntry{key, path, frame});
    map_[key] = lru_.begin();
    current_bytes_ += frame->byte_size();
    evict_if_needed();
  }

 private:
  struct Key {
    std::string path;
    int64_t bucket_us;
    int32_t width = 0;
    int32_t height = 0;
    bool operator==(const Key& o) const {
      return bucket_us == o.bucket_us && width == o.width &&
             height == o.height && path == o.path;
    }
  };

  struct KeyHash {
    size_t operator()(const Key& k) const {
      size_t h1 = std::hash<std::string>{}(k.path);
      size_t h2 = std::hash<int64_t>{}(k.bucket_us);
      size_t h3 = (static_cast<size_t>(static_cast<uint32_t>(k.width)) << 16) ^
                  static_cast<size_t>(static_cast<uint32_t>(k.height));
      return h1 ^ (h2 * 0x9e3779b97f4a7c15ULL + (h1 << 6) + (h1 >> 2)) ^
             (h3 * 0xbf58476d1ce4e5b9ULL);
    }
  };

  struct CacheEntry {
    Key key;
    std::string path;
    std::shared_ptr<const BgraFrame> frame;
  };

  using EntryIt = std::list<CacheEntry>::iterator;

  void evict_if_needed() {
    while (current_bytes_ > max_bytes_ && !lru_.empty()) {
      auto last = std::prev(lru_.end());
      current_bytes_ -= last->frame->byte_size();
      map_.erase(last->key);
      lru_.pop_back();
    }
  }

  std::mutex mu_;
  size_t max_bytes_;
  size_t current_bytes_ = 0;
  std::list<CacheEntry> lru_;
  std::unordered_map<Key, EntryIt, KeyHash> map_;
};

}  // namespace vexumi
