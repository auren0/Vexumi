#include "timeline_model.hpp"

#include <algorithm>
#include <cmath>
#include <nlohmann/json.hpp>

namespace vexumi {
namespace {

TrackKind parse_track_kind(const std::string& s) {
  if (s == "audio") return TrackKind::Audio;
  if (s == "text") return TrackKind::Text;
  return TrackKind::Video;
}

ClipKind parse_clip_kind(const std::string& s) {
  if (s == "image") return ClipKind::Image;
  if (s == "audio") return ClipKind::Audio;
  if (s == "text") return ClipKind::Text;
  return ClipKind::Video;
}

TransitionKind parse_transition_kind(const std::string& s) {
  if (s == "cross_dissolve") return TransitionKind::CrossDissolve;
  if (s == "fade_black") return TransitionKind::FadeBlack;
  return TransitionKind::None;
}

TextAlignMode parse_text_align(const std::string& s) {
  if (s == "left") return TextAlignMode::Left;
  if (s == "right") return TextAlignMode::Right;
  return TextAlignMode::Center;
}

KeyframeInterpolation parse_keyframe_interpolation(const std::string& s) {
  if (s == "hold") return KeyframeInterpolation::Hold;
  if (s == "ease_in" || s == "easeIn") return KeyframeInterpolation::EaseIn;
  if (s == "ease_out" || s == "easeOut") return KeyframeInterpolation::EaseOut;
  if (s == "ease_in_out" || s == "easeInOut") {
    return KeyframeInterpolation::EaseInOut;
  }
  if (s == "bezier") return KeyframeInterpolation::Bezier;
  return KeyframeInterpolation::Linear;
}

// Mirrors KeyframeTangent.tryParse: an object with finite numeric x and y,
// otherwise absent. Never throws on malformed input.
KeyframeTangent parse_keyframe_tangent(const nlohmann::json& jk,
                                       const char* key) {
  KeyframeTangent tangent;
  const auto it = jk.find(key);
  if (it == jk.end() || !it->is_object()) return tangent;
  const auto x = it->find("x");
  const auto y = it->find("y");
  if (x == it->end() || y == it->end() || !x->is_number() ||
      !y->is_number()) {
    return tangent;
  }
  const double dx = x->get<double>();
  const double dy = y->get<double>();
  if (!std::isfinite(dx) || !std::isfinite(dy)) return tangent;
  tangent.present = true;
  tangent.x = dx;
  tangent.y = dy;
  return tangent;
}

KeyframeTrack parse_keyframe_track(const nlohmann::json& j_track) {
  KeyframeTrack track;
  if (!j_track.is_object()) return track;
  track.enabled = j_track.value("enabled", true);
  if (j_track.contains("keyframes") && j_track["keyframes"].is_array()) {
    for (const auto& jk : j_track["keyframes"]) {
      if (!jk.is_object()) continue;
      KeyframePoint pt;
      pt.id = jk.value("id", "");
      pt.offset_us = std::max<int64_t>(0, jk.value("offsetUs", int64_t{0}));
      pt.value = jk.value("value", 0.0);
      pt.interpolation = parse_keyframe_interpolation(
          jk.value("interpolation", "linear"));
      pt.out_tangent = parse_keyframe_tangent(jk, "outTangent");
      pt.in_tangent = parse_keyframe_tangent(jk, "inTangent");
      track.keyframes.push_back(std::move(pt));
    }
    std::stable_sort(
        track.keyframes.begin(), track.keyframes.end(),
        [](const KeyframePoint& a, const KeyframePoint& b) {
          return a.offset_us < b.offset_us;
        });
    // Deduplicate identical offset_us (keep the last keyframe at that timestamp)
    std::vector<KeyframePoint> deduped;
    deduped.reserve(track.keyframes.size());
    for (auto& pt : track.keyframes) {
      if (!deduped.empty() && deduped.back().offset_us == pt.offset_us) {
        deduped.back() = std::move(pt);
      } else {
        deduped.push_back(std::move(pt));
      }
    }
    track.keyframes = std::move(deduped);
  }
  return track;
}

}  // namespace

namespace keyframe_curve {

namespace {
constexpr double kOneThird = 1.0 / 3.0;
}  // namespace

double solve_bezier_param(double t, double x1, double x2) {
  if (t <= 0.0) return 0.0;
  if (t >= 1.0) return 1.0;
  const double cx = 3.0 * x1;
  const double bx = 3.0 * (x2 - x1) - cx;
  const double ax = 1.0 - cx - bx;
  double s = t;
  for (int i = 0; i < 8; ++i) {
    const double err = ((ax * s + bx) * s + cx) * s - t;
    if (err == 0.0) return s;
    const double d = (3.0 * ax * s + 2.0 * bx) * s + cx;
    if (std::fabs(d) < 1e-6) break;
    const double next = s - err / d;
    if (next < 0.0 || next > 1.0) break;
    if (std::fabs(next - s) < 1e-12) return next;
    s = next;
  }
  double lo = 0.0;
  double hi = 1.0;
  for (int i = 0; i < 60; ++i) {
    const double mid = 0.5 * (lo + hi);
    const double x = ((ax * mid + bx) * mid + cx) * mid;
    if (x < t) {
      lo = mid;
    } else {
      hi = mid;
    }
  }
  return 0.5 * (lo + hi);
}

double bezier_value(double p0, double p1, double p2, double p3, double s) {
  const double mt = 1.0 - s;
  return mt * mt * mt * p0 + 3.0 * mt * mt * s * p1 + 3.0 * mt * s * s * p2 +
         s * s * s * p3;
}

double evaluate_bezier_segment(double v0, const KeyframeTangent& out,
                               double v1, const KeyframeTangent& in,
                               double t) {
  const double dv = v1 - v0;
  const double x1 = out.present ? std::clamp(out.x, 0.0, 1.0) : kOneThird;
  const double y1 = v0 + (out.present ? out.y : dv / 3.0);
  const double in_x = in.present ? std::clamp(in.x, 0.0, 1.0) : kOneThird;
  const double y2 = v1 + (in.present ? in.y : -dv / 3.0);
  const double s = (x1 == kOneThird && in_x == kOneThird)
                       ? t
                       : solve_bezier_param(t, x1, 1.0 - in_x);
  return bezier_value(v0, y1, y2, v1, s);
}

}  // namespace keyframe_curve

double KeyframeTrack::evaluate_at(int64_t local_us,
                                  double fallback_value) const {
  if (!enabled || keyframes.empty()) return fallback_value;
  if (keyframes.size() == 1) return keyframes.front().value;
  if (local_us <= keyframes.front().offset_us) return keyframes.front().value;
  if (local_us >= keyframes.back().offset_us) return keyframes.back().value;

  // Offsets are strictly increasing (sorted + deduplicated on parse), so the
  // segment with k0.offset_us <= t < k1.offset_us is found by bisection.
  size_t lo = 0;
  size_t hi = keyframes.size() - 1;
  while (hi - lo > 1) {
    const size_t mid = (lo + hi) / 2;
    if (keyframes[mid].offset_us <= local_us) {
      lo = mid;
    } else {
      hi = mid;
    }
  }
  const auto& k0 = keyframes[lo];
  const auto& k1 = keyframes[hi];
  if (k0.interpolation == KeyframeInterpolation::Hold) {
    return k0.value;
  }
  const int64_t span = k1.offset_us - k0.offset_us;
  if (span <= 0) return k1.value;
  const double t = std::clamp(
      static_cast<double>(local_us - k0.offset_us) / static_cast<double>(span),
      0.0, 1.0);
  if (k0.interpolation == KeyframeInterpolation::Bezier) {
    return keyframe_curve::evaluate_bezier_segment(
        k0.value, k0.out_tangent, k1.value, k1.in_tangent, t);
  }
  double u = t;
  switch (k0.interpolation) {
    case KeyframeInterpolation::Hold:
    case KeyframeInterpolation::Bezier:
      u = 0.0;
      break;
    case KeyframeInterpolation::Linear:
      u = t;
      break;
    case KeyframeInterpolation::EaseIn:
      u = t * t;
      break;
    case KeyframeInterpolation::EaseOut:
      u = 1.0 - (1.0 - t) * (1.0 - t);
      break;
    case KeyframeInterpolation::EaseInOut:
      u = t * t * (3.0 - 2.0 * t);
      break;
  }
  return k0.value + (k1.value - k0.value) * u;
}

ClipTransform ClipTransform::evaluate_at(int64_t local_us) const {
  ClipTransform out;
  out.pos_x = pos_x_track.evaluate_at(local_us, pos_x);
  out.pos_y = pos_y_track.evaluate_at(local_us, pos_y);
  out.scale_x = std::clamp(scale_x_track.evaluate_at(local_us, scale_x),
                           kMinRenderScale, kMaxRenderScale);
  out.scale_y = std::clamp(scale_y_track.evaluate_at(local_us, scale_y),
                           kMinRenderScale, kMaxRenderScale);
  out.rotation_deg = rotation_track.evaluate_at(local_us, rotation_deg);
  out.opacity = std::clamp(opacity_track.evaluate_at(local_us, opacity),
                           kMinRenderOpacity, kMaxRenderOpacity);
  return out;
}

bool TimelineSnapshot::parse_from_json(const std::string& json_str,
                                       TimelineSnapshot& out_snapshot,
                                       std::string& out_error) {
  try {
    auto j = nlohmann::json::parse(json_str);
    TimelineSnapshot snap;
    snap.width = std::max(16, j.value("width", 1920));
    snap.height = std::max(16, j.value("height", 1080));
    snap.background_argb = j.value("backgroundArgb", uint32_t{0xFF000000});
    if (j.contains("masterGain") && j["masterGain"].is_number()) {
      const double gain = j["masterGain"].get<double>();
      if (std::isfinite(gain)) {
        snap.master_gain = static_cast<float>(std::clamp(gain, 0.0, 1.0));
      }
    }
    snap.fps_num = std::max(1, j.value("fpsNum", 30));
    snap.fps_den = std::max(1, j.value("fpsDen", 1));

    if (j.contains("tracks") && j["tracks"].is_array()) {
      for (const auto& jt : j["tracks"]) {
        TimelineTrack t;
        t.id = jt.value("id", "");
        t.kind = parse_track_kind(jt.value("kind", "video"));
        t.order = jt.value("order", 0);
        t.muted = jt.value("muted", false);
        t.hidden = jt.value("hidden", false);
        t.locked = jt.value("locked", false);
        t.volume = std::clamp(jt.value("volume", 1.0), 0.0, 4.0);
        snap.tracks.push_back(std::move(t));
      }
    }

    int64_t max_end_us = 0;
    if (j.contains("clips") && j["clips"].is_array()) {
      for (const auto& jc : j["clips"]) {
        TimelineClip c;
        c.id = jc.value("id", "");
        c.track_id = jc.value("trackId", "");
        c.kind = parse_clip_kind(jc.value("kind", "video"));
        c.source_path = jc.value("sourcePath", "");
        c.audio_source_path = jc.value("audioSourcePath", "");
        c.timeline_start_us = std::max<int64_t>(0, jc.value("timelineStartUs", int64_t{0}));
        c.duration_us = std::max<int64_t>(1, jc.value("durationUs", int64_t{1}));
        c.source_in_us = std::max<int64_t>(0, jc.value("sourceInUs", int64_t{0}));
        c.speed = std::clamp(jc.value("speed", 1.0), 0.1, 16.0);
        c.volume = std::clamp(jc.value("volume", 1.0), 0.0, 4.0);
        c.video_only = jc.value("videoOnly", false);
        c.fade_in_us = std::max<int64_t>(0, jc.value("fadeInUs", int64_t{0}));
        c.fade_out_us = std::max<int64_t>(0, jc.value("fadeOutUs", int64_t{0}));

        if (jc.contains("transform") && jc["transform"].is_object()) {
          const auto& tr = jc["transform"];
          c.transform.pos_x = tr.value("posX", 0.0);
          c.transform.pos_y = tr.value("posY", 0.0);
          c.transform.scale_x = std::clamp(tr.value("scaleX", 1.0), 0.01, 20.0);
          c.transform.scale_y = std::clamp(tr.value("scaleY", 1.0), 0.01, 20.0);
          c.transform.rotation_deg = tr.value("rotationDeg", 0.0);
          c.transform.opacity = std::clamp(tr.value("opacity", 1.0), 0.0, 1.0);
          if (tr.contains("keyframes") && tr["keyframes"].is_object()) {
            const auto& kf = tr["keyframes"];
            if (kf.contains("posX")) {
              c.transform.pos_x_track = parse_keyframe_track(kf["posX"]);
            }
            if (kf.contains("posY")) {
              c.transform.pos_y_track = parse_keyframe_track(kf["posY"]);
            }
            if (kf.contains("scaleX")) {
              c.transform.scale_x_track = parse_keyframe_track(kf["scaleX"]);
            }
            if (kf.contains("scaleY")) {
              c.transform.scale_y_track = parse_keyframe_track(kf["scaleY"]);
            }
            if (kf.contains("rotationDeg")) {
              c.transform.rotation_track =
                  parse_keyframe_track(kf["rotationDeg"]);
            }
            if (kf.contains("opacity")) {
              c.transform.opacity_track = parse_keyframe_track(kf["opacity"]);
            }
          }
        }
        if (jc.contains("placement") && jc["placement"].is_object()) {
          const auto& placement = jc["placement"];
          auto& dest = c.placement;
          dest.enabled = true;
          dest.fill = placement.value("fill", false);
          dest.x = std::clamp(placement.value("x", 0.0), 0.0, 0.98);
          dest.y = std::clamp(placement.value("y", 0.0), 0.0, 0.98);
          dest.width = std::clamp(placement.value("width", 1.0), 0.02, 1.0 - dest.x);
          dest.height = std::clamp(placement.value("height", 1.0), 0.02, 1.0 - dest.y);
        }
        if (jc.contains("crop") && jc["crop"].is_object()) {
          const auto& cr = jc["crop"];
          const double limit = c.placement.enabled ? 0.98 : 0.49;
          c.crop.left = std::clamp(cr.value("left", 0.0), 0.0, limit);
          c.crop.top = std::clamp(cr.value("top", 0.0), 0.0, limit);
          c.crop.right = std::clamp(cr.value("right", 0.0), 0.0, std::min(limit, std::max(0.0, 0.98 - c.crop.left)));
          c.crop.bottom = std::clamp(cr.value("bottom", 0.0), 0.0, std::min(limit, std::max(0.0, 0.98 - c.crop.top)));
        }
        if (jc.contains("effects") && jc["effects"].is_object()) {
          const auto& ef = jc["effects"];
          c.effects.brightness = std::clamp(ef.value("brightness", 0.0), -1.0, 1.0);
          c.effects.contrast = std::clamp(ef.value("contrast", 1.0), 0.0, 3.0);
          c.effects.saturation = std::clamp(ef.value("saturation", 1.0), 0.0, 3.0);
          c.effects.blur_radius = std::clamp(ef.value("blurRadius", 0.0), 0.0, 30.0);
          c.effects.grayscale = std::clamp(ef.value("grayscale", 0.0), 0.0, 1.0);
        }
        if (jc.contains("transitionIn") && jc["transitionIn"].is_object()) {
          const auto& ti = jc["transitionIn"];
          c.transition_in.kind = parse_transition_kind(ti.value("kind", "none"));
          c.transition_in.duration_us = std::max<int64_t>(0, ti.value("durationUs", int64_t{0}));
        }
        if (jc.contains("transitionOut") && jc["transitionOut"].is_object()) {
          const auto& to = jc["transitionOut"];
          c.transition_out.kind = parse_transition_kind(to.value("kind", "none"));
          c.transition_out.duration_us = std::max<int64_t>(0, to.value("durationUs", int64_t{0}));
        }
        if (jc.contains("text") && jc["text"].is_object()) {
          const auto& tx = jc["text"];
          c.text.content = tx.value("content", "");
          c.text.font_family = tx.value("fontFamily", "Segoe UI");
          c.text.font_size = std::clamp(tx.value("fontSize", 56.0), 6.0, 400.0);
          c.text.color_argb = tx.value("colorArgb", uint32_t{0xFFFFFFFF});
          c.text.align = parse_text_align(tx.value("align", "center"));
          c.text.shadow_enabled = tx.value("shadowEnabled", true);
          c.text.shadow_color_argb = tx.value("shadowColorArgb", uint32_t{0xCC000000});
          c.text.shadow_offset_x = tx.value("shadowOffsetX", 2.0);
          c.text.shadow_offset_y = tx.value("shadowOffsetY", 3.0);
          c.text.stroke_enabled = tx.value("strokeEnabled", false);
          c.text.stroke_color_argb =
              tx.value("strokeColorArgb", uint32_t{0xFF000000});
          c.text.stroke_width =
              std::clamp(tx.value("strokeWidth", 2.0), 0.0, 24.0);
          c.text.animation = tx.value("animation", "none");
          c.text.highlight_color_argb =
              tx.value("highlightColorArgb", uint32_t{0xFF00C2FF});
          if (tx.contains("wordTimings") && tx["wordTimings"].is_array()) {
            for (const auto& jw : tx["wordTimings"]) {
              TextWordTiming wt;
              wt.word = jw.value("word", "");
              wt.start_offset_us =
                  std::max<int64_t>(0, jw.value("startOffsetUs", int64_t{0}));
              wt.end_offset_us =
                  std::max<int64_t>(wt.start_offset_us,
                                    jw.value("endOffsetUs", int64_t{0}));
              c.text.word_timings.push_back(std::move(wt));
            }
          }
        }

        max_end_us = std::max(max_end_us, c.timeline_end_us());
        snap.clips.push_back(std::move(c));
      }
    }

    snap.total_duration_us = max_end_us;
    std::stable_sort(snap.tracks.begin(), snap.tracks.end(),
                     [](const TimelineTrack& a, const TimelineTrack& b) {
                       return a.order < b.order;
                     });
    out_snapshot = std::move(snap);
    return true;
  } catch (const std::exception& ex) {
    out_error = ex.what();
    return false;
  }
}

}  // namespace vexumi
