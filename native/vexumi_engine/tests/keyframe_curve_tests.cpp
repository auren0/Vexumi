// Stage 9.6.1 — Bezier keyframe evaluator parity with Dart.
//
// Reads the golden fixture written by test/stage9_6_1_bezier_curves_test.dart
// (expected values = Dart ClipTransform.evaluateAt, rendered and clamped),
// parses each case through TimelineSnapshot::parse_from_json exactly like the
// engine does for preview and export, and compares ClipTransform::evaluate_at.
#include "keyframe_curve_tests.hpp"

#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <fstream>
#include <iostream>
#include <sstream>
#include <string>
#include <vector>

#include <nlohmann/json.hpp>

#include "core/timeline_model.hpp"

#ifndef VEXUMI_KEYFRAME_FIXTURE_PATH
#define VEXUMI_KEYFRAME_FIXTURE_PATH "test/fixtures/keyframe_curves_v1.json"
#endif

namespace {

using vexumi::KeyframeInterpolation;
using vexumi::KeyframeTrack;

#define KF_CHECK(cond, msg)                                              \
  do {                                                                   \
    if (!(cond)) {                                                       \
      std::cerr << "TEST FAILED: " << msg << " (" << #cond << ")\n";     \
      return 1;                                                          \
    }                                                                    \
  } while (0)

// Pre-9.6 evaluator (linear scan, presets only) for bit-identity checks.
bool legacy_evaluate(const KeyframeTrack& track, int64_t t, double fallback,
                     double& out) {
  const auto& k = track.keyframes;
  if (!track.enabled || k.empty()) { out = fallback; return true; }
  if (k.size() == 1) { out = k.front().value; return true; }
  if (t <= k.front().offset_us) { out = k.front().value; return true; }
  if (t >= k.back().offset_us) { out = k.back().value; return true; }
  for (size_t i = 0; i + 1 < k.size(); ++i) {
    const auto& k0 = k[i];
    const auto& k1 = k[i + 1];
    if (t >= k0.offset_us && t < k1.offset_us) {
      if (k0.interpolation == KeyframeInterpolation::Hold) {
        out = k0.value;
        return true;
      }
      const int64_t span = k1.offset_us - k0.offset_us;
      if (span <= 0) { out = k1.value; return true; }
      const double u0 = std::clamp(
          static_cast<double>(t - k0.offset_us) / static_cast<double>(span),
          0.0, 1.0);
      double u = u0;
      switch (k0.interpolation) {
        case KeyframeInterpolation::Linear: u = u0; break;
        case KeyframeInterpolation::EaseIn: u = u0 * u0; break;
        case KeyframeInterpolation::EaseOut:
          u = 1.0 - (1.0 - u0) * (1.0 - u0);
          break;
        case KeyframeInterpolation::EaseInOut:
          u = u0 * u0 * (3.0 - 2.0 * u0);
          break;
        default:
          return false;  // not a legacy track
      }
      out = k0.value + (k1.value - k0.value) * u;
      return true;
    }
  }
  out = k.back().value;
  return true;
}

bool is_legacy_track(const KeyframeTrack& track) {
  for (const auto& k : track.keyframes) {
    if (k.interpolation == KeyframeInterpolation::Bezier) return false;
  }
  return true;
}

double de_casteljau(double p0, double p1, double p2, double p3, double s) {
  const double a = p0 + (p1 - p0) * s;
  const double b = p1 + (p2 - p1) * s;
  const double c = p2 + (p3 - p2) * s;
  const double d = a + (b - a) * s;
  const double e = b + (c - b) * s;
  return d + (e - d) * s;
}

// VEXUMI_KEYFRAME_FIXTURE when set and not empty, else the built-in path.
std::string fixture_path() {
  std::string path;
#ifdef _WIN32
  char* value = nullptr;
  size_t size = 0;
  if (_dupenv_s(&value, &size, "VEXUMI_KEYFRAME_FIXTURE") == 0 &&
      value != nullptr) {
    path = value;
  }
  std::free(value);
#else
  if (const char* value = std::getenv("VEXUMI_KEYFRAME_FIXTURE")) path = value;
#endif
  return path.empty() ? VEXUMI_KEYFRAME_FIXTURE_PATH : path;
}

}  // namespace

int run_keyframe_curve_tests() {
  const std::string path = fixture_path();

  std::ifstream in(path, std::ios::binary);
  KF_CHECK(in.good(), "open keyframe golden fixture " << path);
  std::stringstream buf;
  buf << in.rdbuf();
  const auto fixture = nlohmann::json::parse(buf.str());
  KF_CHECK(fixture.value("version", 0) == 1, "fixture version 1");
  const double tol = fixture.value("tolerance", 1.0);
  KF_CHECK(tol <= 1e-9, "fixture tolerance <= 1e-9");

  static const char* kParams[] = {"posX",  "posY",        "scaleX",
                                  "scaleY", "rotationDeg", "opacity"};
  size_t compared = 0;
  size_t legacy_bitwise = 0;
  double max_diff = 0.0;
  for (const auto& c : fixture.at("cases")) {
    const std::string name = c.at("name").get<std::string>();
    const nlohmann::json timeline = {
        {"width", 1920},
        {"height", 1080},
        {"fpsNum", 30},
        {"fpsDen", 1},
        {"tracks", {{{"id", "v1"}, {"kind", "video"}, {"order", 0}}}},
        {"clips",
         {{{"id", "c1"},
           {"trackId", "v1"},
           {"kind", "video"},
           {"timelineStartUs", 0},
           {"durationUs", 100000000},
           {"transform", c.at("transform")}}}},
    };
    vexumi::TimelineSnapshot snap;
    std::string err;
    KF_CHECK(vexumi::TimelineSnapshot::parse_from_json(timeline.dump(), snap,
                                                       err),
             name << ": parse failed: " << err);
    KF_CHECK(snap.clips.size() == 1, name << ": one clip parsed");
    const auto& tr = snap.clips.front().transform;

    const auto& samples = c.at("samplesUs");
    const auto& expected = c.at("expected");
    for (size_t i = 0; i < samples.size(); ++i) {
      const int64_t t = samples[i].get<int64_t>();
      const vexumi::ClipTransform e = tr.evaluate_at(t);
      const double actual[] = {e.pos_x,   e.pos_y,        e.scale_x,
                               e.scale_y, e.rotation_deg, e.opacity};
      for (int p = 0; p < 6; ++p) {
        const double want = expected.at(kParams[p]).at(i).get<double>();
        const double diff = std::fabs(actual[p] - want);
        max_diff = std::max(max_diff, diff);
        KF_CHECK(diff <= tol, name << " " << kParams[p] << " @" << t
                                   << "us: C++ " << actual[p] << " vs Dart "
                                   << want << " (diff " << diff << ")");
        ++compared;
      }

      // Legacy (preset-only) tracks: new evaluator == pre-9.6 bit for bit.
      const std::pair<const KeyframeTrack*, double> tracks[] = {
          {&tr.pos_x_track, tr.pos_x},
          {&tr.pos_y_track, tr.pos_y},
          {&tr.rotation_track, tr.rotation_deg}};
      for (const auto& [track, fallback] : tracks) {
        if (!is_legacy_track(*track)) continue;
        double legacy = 0.0;
        KF_CHECK(legacy_evaluate(*track, t, fallback, legacy),
                 name << ": legacy evaluator");
        KF_CHECK(track->evaluate_at(t, fallback) == legacy,
                 name << " @" << t << "us: legacy curve changed");
        ++legacy_bitwise;
      }
    }
  }
  KF_CHECK(compared > 5000, "golden comparisons " << compared);
  KF_CHECK(legacy_bitwise > 500, "legacy bitwise checks " << legacy_bitwise);

  // Solver residual for all handle shapes, including degenerate ones.
  const double handles[][2] = {{0, 0},   {1, 1},     {1, 0},  {0, 1},
                               {0.5, 0.5}, {1e-9, 1 - 1e-9}, {0.9, 0.1},
                               {0.05, 0.95}};
  for (const auto& h : handles) {
    for (int i = 0; i <= 400; ++i) {
      const double t = i / 400.0;
      const double s = vexumi::keyframe_curve::solve_bezier_param(t, h[0], h[1]);
      KF_CHECK(s >= 0.0 && s <= 1.0, "solver param in [0, 1]");
      KF_CHECK(std::fabs(de_casteljau(0, h[0], h[1], 1, s) - t) <= 1e-12,
               "solver residual x1=" << h[0] << " x2=" << h[1] << " t=" << t);
    }
  }

  // Malformed tangents never throw and fall back to linear-equivalent.
  {
    const char* json = R"({"tracks":[{"id":"v1","kind":"video"}],
      "clips":[{"id":"c","trackId":"v1","kind":"video","durationUs":1000000,
      "transform":{"keyframes":{"posX":{"keyframes":[
        {"offsetUs":0,"value":0.0,"interpolation":"bezier",
         "outTangent":{"x":"0.5","y":0.1},"tangentMode":42},
        {"offsetUs":1000000,"value":1.0,"inTangent":[0.2,0.3]}]}}}}]})";
    vexumi::TimelineSnapshot snap;
    std::string err;
    KF_CHECK(vexumi::TimelineSnapshot::parse_from_json(json, snap, err),
             "malformed tangents parse: " << err);
    const auto& k = snap.clips.front().transform.pos_x_track.keyframes;
    KF_CHECK(k.size() == 2 && !k[0].out_tangent.present &&
                 !k[1].in_tangent.present &&
                 k[0].interpolation == KeyframeInterpolation::Bezier,
             "malformed tangents ignored");
    const double v =
        snap.clips.front().transform.pos_x_track.evaluate_at(250000, 0.0);
    KF_CHECK(std::fabs(v - 0.25) <= 1e-12, "default handles are linear");
  }

  std::cout << "Keyframe curve parity: " << compared
            << " golden values (max |C++ - Dart| = " << max_diff << "), "
            << legacy_bitwise << " legacy bitwise checks PASS\n";
  return 0;
}
