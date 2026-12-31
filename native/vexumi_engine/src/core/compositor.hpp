#pragma once

#include <cstdint>
#include <functional>
#include <memory>
#include <vector>

#include "frame_cache.hpp"
#include "media_decoder.hpp"
#include "text_renderer.hpp"
#include "timeline_model.hpp"

namespace vexumi {

struct ResolvedLayer {
  const TimelineClip* clip = nullptr;
  std::shared_ptr<const BgraFrame> source_frame;
  double effective_opacity = 1.0;
  double fade_black_factor = 1.0;  // 1.0 = normal, 0.0 = black
  ClipTransform transform;
};

struct LayerGeometry {
  double crop_x, crop_y, crop_width, crop_height;
  double center_x, center_y, width, height;
};

LayerGeometry resolve_layer_geometry(const ResolvedLayer& layer,
                                     int32_t canvas_width,
                                     int32_t canvas_height);

std::shared_ptr<const BgraFrame> blur_layer_source(const ResolvedLayer& layer);

std::vector<ResolvedLayer> gather_layers_at(
    const TimelineSnapshot& snapshot,
    int64_t time_us,
    int32_t canvas_width,
    int32_t canvas_height,
    MediaDecoderPool& decoder_pool,
    FrameCache* frame_cache,
    TextRenderer& text_renderer,
    const std::function<bool()>& is_stale = nullptr,
    bool scale_to_canvas = false,
    bool fast_scrub = false,
    bool* out_aborted = nullptr,
    bool* out_is_exact = nullptr);

class CompositorCpu {
 public:
  bool composite_layers(const std::vector<ResolvedLayer>& layers,
                        int32_t out_width,
                        int32_t out_height,
                        std::vector<uint8_t>& out_bgra,
                        uint32_t background_argb = 0xFF000000);

  bool render_frame(const TimelineSnapshot& snapshot,
                    int64_t time_us,
                    int32_t out_width,
                    int32_t out_height,
                    MediaDecoderPool& decoder_pool,
                    FrameCache* frame_cache,
                    TextRenderer& text_renderer,
                    std::vector<uint8_t>& out_bgra,
                    const std::function<bool()>& is_stale = nullptr);
};

}  // namespace vexumi
