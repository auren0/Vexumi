#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>

extern "C" {
#include <libavutil/avutil.h>
#include <libavutil/mathematics.h>
#include <libavutil/rational.h>
}

namespace vexumi {

inline int64_t clamp_non_negative(int64_t v) {
  return v < 0 ? 0 : v;
}

inline int64_t frame_index_to_us(int64_t frame_index,
                                 int32_t fps_num,
                                 int32_t fps_den) {
  if (fps_num <= 0 || fps_den <= 0) return 0;
  // Exact integer math: frame * fps_den * 1_000_000 / fps_num
  return av_rescale_q(frame_index, AVRational{fps_den, fps_num},
                      AVRational{1, 1000000});
}

inline int64_t us_to_frame_index(int64_t time_us,
                                 int32_t fps_num,
                                 int32_t fps_den) {
  if (fps_num <= 0 || fps_den <= 0) return 0;
  return av_rescale_q(time_us, AVRational{1, 1000000},
                      AVRational{fps_den, fps_num});
}

inline int64_t pts_to_us(int64_t pts, AVRational time_base) {
  if (pts == AV_NOPTS_VALUE || time_base.den <= 0) return 0;
  return av_rescale_q(pts, time_base, AVRational{1, 1000000});
}

inline int64_t us_to_pts(int64_t time_us, AVRational time_base) {
  if (time_base.num <= 0) return 0;
  return av_rescale_q(time_us, AVRational{1, 1000000}, time_base);
}

}  // namespace vexumi
