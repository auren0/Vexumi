#pragma once

#include <cstddef>
#include <list>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>

#include "frame_cache.hpp"
#include "timeline_model.hpp"

namespace vexumi {

class TextRenderer {
 public:
  static constexpr size_t kDefaultMaxCacheBytes = 32ULL * 1024 * 1024;

  explicit TextRenderer(size_t max_cache_bytes = kDefaultMaxCacheBytes)
      : max_cache_bytes_(max_cache_bytes) {}
  ~TextRenderer() = default;

  std::shared_ptr<const BgraFrame> render(const ClipTextData& text,
                                          int32_t canvas_width,
                                          int32_t canvas_height,
                                          int64_t local_us);
  void set_budget_bytes(size_t max_cache_bytes);
  size_t current_bytes();
  size_t entry_count();
  void clear_cache();

 private:
  struct CacheEntry {
    std::string key;
    std::shared_ptr<const BgraFrame> frame;
    size_t bytes = 0;
  };
  using EntryIt = std::list<CacheEntry>::iterator;

  void evict_if_needed_locked();

  std::shared_ptr<const BgraFrame> rasterize_impl(const ClipTextData& text,
                                                  int32_t canvas_width,
                                                  int32_t canvas_height,
                                                  int64_t local_us);

  std::mutex mu_;
  size_t max_cache_bytes_ = kDefaultMaxCacheBytes;
  size_t current_bytes_ = 0;
  std::list<CacheEntry> lru_;
  std::unordered_map<std::string, EntryIt> cache_;
};

}  // namespace vexumi
