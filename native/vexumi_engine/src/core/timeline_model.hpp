#pragma once

#include <cstdint>
#include <string>
#include <vector>

namespace vexumi {

enum class TrackKind {
  Video = 0,
  Audio = 1,
  Text = 2,
};

enum class ClipKind {
  Video = 0,
  Image = 1,
  Audio = 2,
  Text = 3,
};

enum class TransitionKind {
  None = 0,
  CrossDissolve = 1,
  FadeBlack = 2,
};

enum class TextAlignMode {
  Left = 0,
  Center = 1,
  Right = 2,
};

enum class KeyframeInterpolation {
  Hold = 0,
  Linear = 1,
  EaseIn = 2,
  EaseOut = 3,
  EaseInOut = 4,
  Bezier = 5,
};

// Bezier handle (see KeyframeTangent in lib/domain/models/effects.dart):
// x is a fraction [0, 1] of the adjacent segment duration (clamped on
// evaluation), y an absolute value offset in parameter units.
struct KeyframeTangent {
  bool present = false;
  double x = 0.0;
  double y = 0.0;
};

struct KeyframePoint {
  std::string id;
  int64_t offset_us = 0;
  double value = 0.0;
  KeyframeInterpolation interpolation = KeyframeInterpolation::Linear;
  KeyframeTangent out_tangent;  // used when interpolation == Bezier
  KeyframeTangent in_tangent;   // used when the previous key is Bezier
};

// Curve math mirrored bit-for-bit from KeyframeCurveMath (Dart). Keep the
// operation order identical; test/fixtures/keyframe_curves_v1.json checks it.
namespace keyframe_curve {
double solve_bezier_param(double t, double x1, double x2);
double bezier_value(double p0, double p1, double p2, double p3, double s);
double evaluate_bezier_segment(double v0, const KeyframeTangent& out,
                               double v1, const KeyframeTangent& in,
                               double t);
}  // namespace keyframe_curve

struct KeyframeTrack {
  bool enabled = true;
  std::vector<KeyframePoint> keyframes;  // strictly increasing offset_us

  bool is_active() const { return enabled && !keyframes.empty(); }

  double evaluate_at(int64_t local_us, double fallback_value) const;
};

// Render limits, shared with ClipTransform.clampRendered (Dart).
constexpr double kMinRenderScale = 0.01;
constexpr double kMaxRenderScale = 20.0;
constexpr double kMinRenderOpacity = 0.0;
constexpr double kMaxRenderOpacity = 1.0;

struct ClipTransform {
  double pos_x = 0.0;      // Normalized canvas offset [-1.0 .. 1.0], 0 = center
  double pos_y = 0.0;      // Normalized canvas offset [-1.0 .. 1.0], 0 = center
  double scale_x = 1.0;    // Scale multiplier
  double scale_y = 1.0;    // Scale multiplier
  double rotation_deg = 0.0;
  double opacity = 1.0;    // 0.0 .. 1.0

  KeyframeTrack pos_x_track;
  KeyframeTrack pos_y_track;
  KeyframeTrack scale_x_track;
  KeyframeTrack scale_y_track;
  KeyframeTrack rotation_track;
  KeyframeTrack opacity_track;

  ClipTransform evaluate_at(int64_t local_us) const;
};

struct ClipCrop {
  double left = 0.0;
  double top = 0.0;
  double right = 0.0;
  double bottom = 0.0;
};

struct ClipPlacement {
  bool enabled = false;
  bool fill = false;
  double x = 0.0;
  double y = 0.0;
  double width = 1.0;
  double height = 1.0;
};

struct ClipEffects {
  double brightness = 0.0;   // -1.0 .. 1.0
  double contrast = 1.0;     // 0.0 .. 3.0
  double saturation = 1.0;   // 0.0 .. 3.0
  double blur_radius = 0.0;  // 0.0 .. 30.0
  double grayscale = 0.0;    // 0.0 .. 1.0
};

struct ClipTransition {
  TransitionKind kind = TransitionKind::None;
  int64_t duration_us = 0;
};

struct TextWordTiming {
  std::string word;
  int64_t start_offset_us = 0;
  int64_t end_offset_us = 0;
};

struct ClipTextData {
  std::string content;
  std::string font_family = "Segoe UI";
  double font_size = 56.0;
  uint32_t color_argb = 0xFFFFFFFF;
  TextAlignMode align = TextAlignMode::Center;
  bool shadow_enabled = true;
  uint32_t shadow_color_argb = 0xCC000000;
  double shadow_offset_x = 2.0;
  double shadow_offset_y = 3.0;
  bool stroke_enabled = false;
  uint32_t stroke_color_argb = 0xFF000000;
  double stroke_width = 2.0;
  std::string animation = "none";
  uint32_t highlight_color_argb = 0xFF00C2FF;
  std::vector<TextWordTiming> word_timings;
};

struct TimelineClip {
  std::string id;
  std::string track_id;
  ClipKind kind = ClipKind::Video;
  std::string source_path;
  std::string audio_source_path;
  int64_t timeline_start_us = 0;
  int64_t duration_us = 0;
  int64_t source_in_us = 0;
  double speed = 1.0;
  double volume = 1.0;
  bool video_only = false;
  int64_t fade_in_us = 0;
  int64_t fade_out_us = 0;
  ClipTransform transform;
  ClipCrop crop;
  ClipPlacement placement;
  ClipEffects effects;
  ClipTransition transition_in;
  ClipTransition transition_out;
  ClipTextData text;

  int64_t timeline_end_us() const { return timeline_start_us + duration_us; }
};

struct TimelineTrack {
  std::string id;
  TrackKind kind = TrackKind::Video;
  int32_t order = 0;
  bool muted = false;
  bool hidden = false;
  bool locked = false;
  double volume = 1.0;
};

struct TimelineSnapshot {
  uint64_t version = 0;
  float master_gain = 1.0f;
  uint32_t background_argb = 0xFF000000;
  int32_t width = 1920;
  int32_t height = 1080;
  int32_t fps_num = 30;
  int32_t fps_den = 1;
  int64_t total_duration_us = 0;
  std::vector<TimelineTrack> tracks;
  std::vector<TimelineClip> clips;

  static bool parse_from_json(const std::string& json_str,
                              TimelineSnapshot& out_snapshot,
                              std::string& out_error);
};

}  // namespace vexumi
