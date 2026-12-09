#pragma once

#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>

#include "frame_cache.hpp"
#include "timeline_model.hpp"

namespace vexumi {

class TextRenderer {
 public:
  TextRenderer() = default;
  ~TextRenderer() = default;

  std::shared_ptr<const BgraFrame> render(const ClipTextData& text,
                                          int32_t canvas_width,
                                          int32_t canvas_height,
                                          int64_t local_us);
  void clear_cache();

 private:
  std::shared_ptr<const BgraFrame> rasterize_impl(const ClipTextData& text,
                                                  int32_t canvas_width,
                                                  int32_t canvas_height,
                                                  int64_t local_us);

  std::mutex mu_;
  std::unordered_map<std::string, std::shared_ptr<const BgraFrame>> cache_;
};

}  // namespace vexumi
