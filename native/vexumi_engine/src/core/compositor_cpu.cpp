#include "compositor.hpp"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <map>
#include <string_view>
#include <thread>
#include <tuple>

namespace vexumi {
namespace {

constexpr double kPi = 3.14159265358979323846;

double compute_transition_alpha(const TimelineClip& clip,
                                int64_t local_us,
                                double base_opacity,
                                double& out_black_factor) {
  double alpha = std::clamp(base_opacity, 0.0, 1.0);
  out_black_factor = 1.0;

  if (clip.transition_in.kind != TransitionKind::None &&
      clip.transition_in.duration_us > 0 &&
      local_us < clip.transition_in.duration_us) {
    double t = std::clamp(static_cast<double>(local_us) /
                              static_cast<double>(clip.transition_in.duration_us),
                          0.0, 1.0);
    if (clip.transition_in.kind == TransitionKind::CrossDissolve) {
      alpha *= t;
    } else if (clip.transition_in.kind == TransitionKind::FadeBlack) {
      out_black_factor = std::min(out_black_factor, t);
    }
  }

  const int64_t remaining_us = clip.duration_us - local_us;
  if (clip.transition_out.kind != TransitionKind::None &&
      clip.transition_out.duration_us > 0 &&
      remaining_us < clip.transition_out.duration_us) {
    double t = std::clamp(static_cast<double>(remaining_us) /
                              static_cast<double>(clip.transition_out.duration_us),
                          0.0, 1.0);
    if (clip.transition_out.kind == TransitionKind::CrossDissolve) {
      alpha *= t;
    } else if (clip.transition_out.kind == TransitionKind::FadeBlack) {
      out_black_factor = std::min(out_black_factor, t);
    }
  }
  return alpha;
}

inline uint8_t clamp_u8(double v) {
  if (v <= 0.0) return 0;
  if (v >= 255.0) return 255;
  return static_cast<uint8_t>(v + 0.5);
}

void box_blur_bgra(std::vector<uint8_t>& buf, int32_t w, int32_t h, int32_t radius) {
  if (radius <= 0 || w <= 1 || h <= 1) return;
  radius = std::min(radius, 30);
  std::vector<uint8_t> tmp(buf.size());

  const int32_t win = radius * 2 + 1;
  // Horizontal pass
  for (int32_t y = 0; y < h; ++y) {
    int32_t sb = 0, sg = 0, sr = 0, sa = 0;
    const uint8_t* row = buf.data() + static_cast<size_t>(y) * w * 4;
    uint8_t* dst = tmp.data() + static_cast<size_t>(y) * w * 4;
    for (int32_t k = -radius; k <= radius; ++k) {
      int32_t cx = std::clamp(k, 0, w - 1);
      sb += row[cx * 4 + 0];
      sg += row[cx * 4 + 1];
      sr += row[cx * 4 + 2];
      sa += row[cx * 4 + 3];
    }
    for (int32_t x = 0; x < w; ++x) {
      dst[x * 4 + 0] = static_cast<uint8_t>(sb / win);
      dst[x * 4 + 1] = static_cast<uint8_t>(sg / win);
      dst[x * 4 + 2] = static_cast<uint8_t>(sr / win);
      dst[x * 4 + 3] = static_cast<uint8_t>(sa / win);

      int32_t add_x = std::clamp(x + radius + 1, 0, w - 1);
      int32_t rem_x = std::clamp(x - radius, 0, w - 1);
      sb += row[add_x * 4 + 0] - row[rem_x * 4 + 0];
      sg += row[add_x * 4 + 1] - row[rem_x * 4 + 1];
      sr += row[add_x * 4 + 2] - row[rem_x * 4 + 2];
      sa += row[add_x * 4 + 3] - row[rem_x * 4 + 3];
    }
  }
  // Vertical pass
  for (int32_t x = 0; x < w; ++x) {
    int32_t sb = 0, sg = 0, sr = 0, sa = 0;
    for (int32_t k = -radius; k <= radius; ++k) {
      int32_t cy = std::clamp(k, 0, h - 1);
      const uint8_t* p = tmp.data() + (static_cast<size_t>(cy) * w + x) * 4;
      sb += p[0];
      sg += p[1];
      sr += p[2];
      sa += p[3];
    }
    for (int32_t y = 0; y < h; ++y) {
      uint8_t* d = buf.data() + (static_cast<size_t>(y) * w + x) * 4;
      d[0] = static_cast<uint8_t>(sb / win);
      d[1] = static_cast<uint8_t>(sg / win);
      d[2] = static_cast<uint8_t>(sr / win);
      d[3] = static_cast<uint8_t>(sa / win);

      int32_t add_y = std::clamp(y + radius + 1, 0, h - 1);
      int32_t rem_y = std::clamp(y - radius, 0, h - 1);
      const uint8_t* pa = tmp.data() + (static_cast<size_t>(add_y) * w + x) * 4;
      const uint8_t* pr = tmp.data() + (static_cast<size_t>(rem_y) * w + x) * 4;
      sb += pa[0] - pr[0];
      sg += pa[1] - pr[1];
      sr += pa[2] - pr[2];
      sa += pa[3] - pr[3];
    }
  }
}

}  // namespace

LayerGeometry resolve_layer_geometry(const ResolvedLayer& layer,
                                     int32_t canvas_width,
                                     int32_t canvas_height) {
  const auto& crop = layer.clip->crop;
  const auto& dest = layer.clip->placement;
  const auto& src = *layer.source_frame;
  double x = crop.left * src.width;
  double y = crop.top * src.height;
  double width = std::max(1.0, (1.0 - crop.left - crop.right) * src.width);
  double height = std::max(1.0, (1.0 - crop.top - crop.bottom) * src.height);
  const double dest_width = dest.width * canvas_width;
  const double dest_height = dest.height * canvas_height;
  if (dest.fill) {
    const double visible_width = std::min(width, height * dest_width / dest_height);
    const double visible_height = std::min(height, width * dest_height / dest_width);
    x += (width - visible_width) * 0.5;
    y += (height - visible_height) * 0.5;
    width = visible_width;
    height = visible_height;
  }
  const double fit = std::min(dest_width / width, dest_height / height);
  return {x, y, width, height,
          (dest.x + dest.width * 0.5 + layer.transform.pos_x * 0.5) * canvas_width,
          (dest.y + dest.height * 0.5 + layer.transform.pos_y * 0.5) * canvas_height,
          width * fit * std::max(0.01, layer.transform.scale_x),
          height * fit * std::max(0.01, layer.transform.scale_y)};
}

std::shared_ptr<const BgraFrame> blur_layer_source(const ResolvedLayer& layer) {
  const auto& src = layer.source_frame;
  const double radius = layer.clip->effects.blur_radius * src->height / 1080.0;
  if (radius < 0.5) return src;
  auto blurred = std::make_shared<BgraFrame>(*src);
  box_blur_bgra(blurred->pixels, blurred->width, blurred->height,
                static_cast<int32_t>(std::lround(radius)));
  return blurred;
}

std::vector<ResolvedLayer> gather_layers_at(
    const TimelineSnapshot& snapshot,
    int64_t time_us,
    int32_t canvas_width,
    int32_t canvas_height,
    MediaDecoderPool& decoder_pool,
    FrameCache* frame_cache,
    TextRenderer& text_renderer,
    const std::function<bool()>& is_stale,
    bool scale_to_canvas,
    bool fast_scrub,
    bool* out_aborted,
    bool* out_is_exact) {
  if (out_aborted) *out_aborted = false;
  if (out_is_exact) *out_is_exact = true;
  // Share oriented frames only within this render and at identical source times.
  // Each independently timed clip keeps its own decoder-pool session.
  using FrameKey =
      std::tuple<std::string_view, bool, int64_t, double, int32_t, int32_t>;
  std::map<FrameKey, std::shared_ptr<const BgraFrame>> decoded;
  std::vector<std::string> active_frame_clip_ids;
  for (const auto& t : snapshot.tracks) {
    if (t.kind == TrackKind::Audio || t.hidden) continue;
    for (const auto& clip : snapshot.clips) {
      if (clip.track_id != t.id || clip.kind == ClipKind::Audio ||
          clip.kind == ClipKind::Text) {
        continue;
      }
      if (time_us >= clip.timeline_start_us && time_us < clip.timeline_end_us()) {
        if (!clip.id.empty()) active_frame_clip_ids.push_back(clip.id);
      }
    }
  }

  std::vector<ResolvedLayer> layers;
  for (const auto& t : snapshot.tracks) {
    if (is_stale && is_stale()) {
      if (out_aborted) *out_aborted = true;
      layers.clear();
      return layers;
    }
    if (t.kind == TrackKind::Audio || t.hidden) continue;
    for (const auto& clip : snapshot.clips) {
      if (is_stale && is_stale()) {
        if (out_aborted) *out_aborted = true;
        layers.clear();
        return layers;
      }
      if (clip.track_id != t.id) continue;
      if (clip.kind == ClipKind::Audio) continue;
      if (time_us < clip.timeline_start_us || time_us >= clip.timeline_end_us()) {
        continue;
      }

      const int64_t local_us = time_us - clip.timeline_start_us;
      const ClipTransform eval_tr = clip.transform.evaluate_at(local_us);
      double fade_black = 1.0;
      double eff_opacity = compute_transition_alpha(
          clip, local_us, eval_tr.opacity, fade_black);
      if (eff_opacity <= 0.001) continue;

      std::shared_ptr<const BgraFrame> frame;
      if (clip.kind == ClipKind::Text) {
        frame = text_renderer.render(clip.text, canvas_width, canvas_height,
                                     local_us);
      } else {
        const bool is_img = (clip.kind == ClipKind::Image);
        const int64_t src_us = is_img ? 0 : clip.source_in_us +
            static_cast<int64_t>(std::llround(static_cast<double>(local_us) * clip.speed));
        int32_t max_w = 0;
        int32_t max_h = 0;
        if (scale_to_canvas && !is_img && canvas_width > 0 && canvas_height > 0) {
          const double vis_x =
              std::max(0.05, 1.0 - clip.crop.left - clip.crop.right);
          const double vis_y =
              std::max(0.05, 1.0 - clip.crop.top - clip.crop.bottom);
          const double dest_w = std::max(0.02, clip.placement.width) *
                                static_cast<double>(canvas_width);
          const double dest_h = std::max(0.02, clip.placement.height) *
                                static_cast<double>(canvas_height);
          double need_w =
              (dest_w * std::max(1.0, std::abs(eval_tr.scale_x))) / vis_x;
          double need_h =
              (dest_h * std::max(1.0, std::abs(eval_tr.scale_y))) / vis_y;
          if (clip.placement.fill) {
            const double max_dim = std::max(need_w, need_h) * 2.0;
            need_w = max_dim;
            need_h = max_dim;
          }
          max_w = std::clamp(static_cast<int32_t>(std::ceil(need_w)), 64, 7680);
          max_h = std::clamp(static_cast<int32_t>(std::ceil(need_h)), 64, 4320);
        }
        const FrameKey key{clip.source_path, is_img, src_us, clip.speed, max_w,
                           max_h};
        const auto shared = decoded.find(key);
        if (shared != decoded.end()) {
          frame = shared->second;
        } else if (auto dec = decoder_pool.get_video(clip.source_path, is_img,
                                                     clip.id,
                                                     &active_frame_clip_ids)) {
          VideoDecodeOptions dec_opts{};
          dec_opts.max_width = max_w;
          dec_opts.max_height = max_h;
          dec_opts.fast_scrub = fast_scrub;
          dec_opts.should_abort = is_stale;
          bool clip_aborted = false;
          bool clip_exact = true;
          dec_opts.out_aborted = &clip_aborted;
          dec_opts.out_is_exact = &clip_exact;
          frame = dec->decode_frame_with_options(src_us, frame_cache, dec_opts);
          if (clip_aborted) {
            if (out_aborted) *out_aborted = true;
            layers.clear();
            return layers;
          }
          if (!clip_exact && out_is_exact) {
            *out_is_exact = false;
          }
          if (frame && !frame->pixels.empty()) decoded.emplace(key, frame);
        }
      }

      if (frame && !frame->pixels.empty()) {
        layers.push_back(ResolvedLayer{&clip, std::move(frame), eff_opacity,
                                       fade_black, eval_tr});
      }
    }
  }
  return layers;
}

bool CompositorCpu::composite_layers(const std::vector<ResolvedLayer>& layers,
                                     int32_t out_width,
                                     int32_t out_height,
                                     std::vector<uint8_t>& out_bgra,
                                     uint32_t background_argb) {
  if (out_width <= 0 || out_height <= 0) return false;
  out_bgra.resize(static_cast<size_t>(out_width) * static_cast<size_t>(out_height) * 4);
  uint32_t* dst32 = reinterpret_cast<uint32_t*>(out_bgra.data());
  std::fill(dst32, dst32 + static_cast<size_t>(out_width) * out_height,
            background_argb | 0xFF000000u);

  for (const auto& layer : layers) {
    const TimelineClip& clip = *layer.clip;
    const BgraFrame& src = *layer.source_frame;
    if (src.width <= 0 || src.height <= 0) continue;

    const auto geometry = resolve_layer_geometry(layer, out_width, out_height);
    const double crop_l = geometry.crop_x;
    const double crop_t = geometry.crop_y;
    const double crop_w = geometry.crop_width;
    const double crop_h = geometry.crop_height;
    const double cx = geometry.center_x;
    const double cy = geometry.center_y;
    const double rad = -layer.transform.rotation_deg * kPi / 180.0;
    const double cos_r = std::cos(rad);
    const double sin_r = std::sin(rad);

    const auto src_ptr = blur_layer_source(layer);

    const bool has_color_fx =
        std::abs(clip.effects.brightness) > 1e-4 ||
        std::abs(clip.effects.contrast - 1.0) > 1e-4 ||
        std::abs(clip.effects.saturation - 1.0) > 1e-4 ||
        clip.effects.grayscale > 1e-4 ||
        layer.fade_black_factor < 0.999;

    const uint8_t* spix = src_ptr->pixels.data();
    const int32_t sw = src_ptr->width;
    const int32_t sh = src_ptr->height;

    const double half_bw = geometry.width * 0.5;
    const double half_bh = geometry.height * 0.5;
    const double max_r = std::hypot(half_bw, half_bh) + 2.0;
    const int32_t min_y = std::max<int32_t>(0, static_cast<int32_t>(std::floor(cy - max_r)));
    const int32_t max_y = std::min<int32_t>(out_height - 1, static_cast<int32_t>(std::ceil(cy + max_r)));
    const int32_t min_x = std::max<int32_t>(0, static_cast<int32_t>(std::floor(cx - max_r)));
    const int32_t max_x = std::min<int32_t>(out_width - 1, static_cast<int32_t>(std::ceil(cx + max_r)));

    const double inv_scale_x = crop_w / geometry.width;
    const double inv_scale_y = crop_h / geometry.height;
    const double crop_cx = crop_l + crop_w * 0.5;
    const double crop_cy = crop_t + crop_h * 0.5;

    auto render_rows = [&](int32_t y_start, int32_t y_end_inclusive) {
      for (int32_t dy = y_start; dy <= y_end_inclusive; ++dy) {
        const double rel_y = (dy + 0.5) - cy;
        uint8_t* drow = out_bgra.data() + static_cast<size_t>(dy) * out_width * 4;

        for (int32_t dx = min_x; dx <= max_x; ++dx) {
          const double rel_x = (dx + 0.5) - cx;
          const double rx = rel_x * cos_r - rel_y * sin_r;
          const double ry = rel_x * sin_r + rel_y * cos_r;

          double src_x = crop_cx + rx * inv_scale_x;
          double src_y = crop_cy + ry * inv_scale_y;
          if (src_x < crop_l || src_x >= crop_l + crop_w ||
              src_y < crop_t || src_y >= crop_t + crop_h) {
            continue;
          }
          if (clip.placement.enabled) {
            const double pad_x = std::min(0.5, crop_w * 0.5);
            const double pad_y = std::min(0.5, crop_h * 0.5);
            src_x = std::clamp(src_x, crop_l + pad_x, crop_l + pad_x + (crop_w - 2 * pad_x));
            src_y = std::clamp(src_y, crop_t + pad_y, crop_t + pad_y + (crop_h - 2 * pad_y));
          }

          // Bilinear sample
          const int32_t ix0 = std::clamp(static_cast<int32_t>(std::floor(src_x - 0.5)), 0, sw - 1);
          const int32_t iy0 = std::clamp(static_cast<int32_t>(std::floor(src_y - 0.5)), 0, sh - 1);
          const int32_t ix1 = std::min(ix0 + 1, sw - 1);
          const int32_t iy1 = std::min(iy0 + 1, sh - 1);
          const double fx = std::clamp((src_x - 0.5) - ix0, 0.0, 1.0);
          const double fy = std::clamp((src_y - 0.5) - iy0, 0.0, 1.0);

          const uint8_t* p00 = spix + (static_cast<size_t>(iy0) * sw + ix0) * 4;
          const uint8_t* p10 = spix + (static_cast<size_t>(iy0) * sw + ix1) * 4;
          const uint8_t* p01 = spix + (static_cast<size_t>(iy1) * sw + ix0) * 4;
          const uint8_t* p11 = spix + (static_cast<size_t>(iy1) * sw + ix1) * 4;

          const double w00 = (1.0 - fx) * (1.0 - fy);
          const double w10 = fx * (1.0 - fy);
          const double w01 = (1.0 - fx) * fy;
          const double w11 = fx * fy;

          double b = p00[0] * w00 + p10[0] * w10 + p01[0] * w01 + p11[0] * w11;
          double g = p00[1] * w00 + p10[1] * w10 + p01[1] * w01 + p11[1] * w11;
          double r = p00[2] * w00 + p10[2] * w10 + p01[2] * w01 + p11[2] * w11;
          double a = (p00[3] * w00 + p10[3] * w10 + p01[3] * w01 + p11[3] * w11) / 255.0;

          a *= layer.effective_opacity;
          if (a <= 0.002) continue;

          if (has_color_fx) {
            // Normalize [0..1]
            double rn = r / 255.0;
            double gn = g / 255.0;
            double bn = b / 255.0;

            // Contrast around 0.5 + Brightness
            rn = (rn - 0.5) * clip.effects.contrast + 0.5 + clip.effects.brightness;
            gn = (gn - 0.5) * clip.effects.contrast + 0.5 + clip.effects.brightness;
            bn = (bn - 0.5) * clip.effects.contrast + 0.5 + clip.effects.brightness;

            // Saturation & Grayscale
            double luma = 0.2126 * rn + 0.7152 * gn + 0.0722 * bn;
            double sat = clip.effects.saturation * (1.0 - clip.effects.grayscale);
            rn = luma + (rn - luma) * sat;
            gn = luma + (gn - luma) * sat;
            bn = luma + (bn - luma) * sat;

            // Fade to/from black
            rn *= layer.fade_black_factor;
            gn *= layer.fade_black_factor;
            bn *= layer.fade_black_factor;

            r = std::clamp(rn, 0.0, 1.0) * 255.0;
            g = std::clamp(gn, 0.0, 1.0) * 255.0;
            b = std::clamp(bn, 0.0, 1.0) * 255.0;
          }

          if (a >= 0.998) {
            drow[dx * 4 + 0] = clamp_u8(b);
            drow[dx * 4 + 1] = clamp_u8(g);
            drow[dx * 4 + 2] = clamp_u8(r);
            drow[dx * 4 + 3] = 255;
          } else {
            const double inv_a = 1.0 - a;
            drow[dx * 4 + 0] = clamp_u8(b * a + drow[dx * 4 + 0] * inv_a);
            drow[dx * 4 + 1] = clamp_u8(g * a + drow[dx * 4 + 1] * inv_a);
            drow[dx * 4 + 2] = clamp_u8(r * a + drow[dx * 4 + 2] * inv_a);
            drow[dx * 4 + 3] = 255;
          }
        }
      }
    };

    const int32_t row_count = max_y - min_y + 1;
    const int64_t area =
        static_cast<int64_t>(row_count) * static_cast<int64_t>(max_x - min_x + 1);
    const unsigned int hw_threads = std::thread::hardware_concurrency();
    const int32_t stripe_threads =
        (row_count >= 64 && area >= 65536 && hw_threads > 1)
            ? std::min<int32_t>(8, static_cast<int32_t>(hw_threads))
            : 1;

    if (stripe_threads <= 1) {
      render_rows(min_y, max_y);
    } else {
      std::vector<std::thread> workers;
      workers.reserve(static_cast<size_t>(stripe_threads - 1));
      const int32_t rows_per_thread = (row_count + stripe_threads - 1) / stripe_threads;
      for (int32_t t = 0; t < stripe_threads; ++t) {
        const int32_t ys = min_y + t * rows_per_thread;
        if (ys > max_y) break;
        const int32_t ye = std::min(max_y, ys + rows_per_thread - 1);
        if (t + 1 == stripe_threads || ye == max_y) {
          render_rows(ys, ye);
        } else {
          workers.emplace_back(render_rows, ys, ye);
        }
      }
      for (auto& w : workers) {
        if (w.joinable()) w.join();
      }
    }
  }

  return true;
}

bool CompositorCpu::render_frame(const TimelineSnapshot& snapshot,
                                 int64_t time_us,
                                 int32_t out_width,
                                 int32_t out_height,
                                 MediaDecoderPool& decoder_pool,
                                 FrameCache* frame_cache,
                                 TextRenderer& text_renderer,
                                 std::vector<uint8_t>& out_bgra,
                                 const std::function<bool()>& is_stale) {
  if (out_width <= 0 || out_height <= 0) return false;
  auto layers = gather_layers_at(snapshot, time_us, out_width, out_height,
                                 decoder_pool, frame_cache, text_renderer,
                                 is_stale);
  if (is_stale && is_stale()) return false;
  return composite_layers(layers, out_width, out_height, out_bgra,
                          snapshot.background_argb);
}

}  // namespace vexumi
