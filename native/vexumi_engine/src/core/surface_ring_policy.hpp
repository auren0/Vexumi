#pragma once

#include <cstdint>
#include <limits>

namespace vexumi {

struct SurfaceSlotState {
  int32_t active_readers = 0;
  uint64_t last_used_seq = 0;
};

// Selects a back-buffer slot index without overwriting:
// 1. the current published front slot (when has_valid_frame is true),
// 2. the slot most recently handed to the host/Flutter (last_acquired_index),
// 3. any slot with active_readers > 0.
// Among eligible slots, picks the least recently used (smallest last_used_seq).
inline int select_back_surface_slot(const SurfaceSlotState* slots,
                                    int slot_count,
                                    bool has_valid_frame,
                                    int front_index,
                                    int last_acquired_index) {
  if (!slots || slot_count <= 0) return -1;

  int best_protected_free = -1;
  uint64_t best_protected_free_seq = std::numeric_limits<uint64_t>::max();
  int best_non_front_free = -1;
  uint64_t best_non_front_free_seq = std::numeric_limits<uint64_t>::max();
  int best_non_front_any = -1;
  uint64_t best_non_front_any_seq = std::numeric_limits<uint64_t>::max();

  for (int i = 0; i < slot_count; ++i) {
    if (has_valid_frame && i == front_index) continue;
    const bool is_last_acquired = (i == last_acquired_index);
    const bool no_readers = (slots[i].active_readers <= 0);
    const uint64_t seq = slots[i].last_used_seq;

    if (!is_last_acquired && no_readers && seq < best_protected_free_seq) {
      best_protected_free_seq = seq;
      best_protected_free = i;
    }
    if (no_readers && seq < best_non_front_free_seq) {
      best_non_front_free_seq = seq;
      best_non_front_free = i;
    }
    if (seq < best_non_front_any_seq) {
      best_non_front_any_seq = seq;
      best_non_front_any = i;
    }
  }

  if (best_protected_free >= 0) return best_protected_free;
  if (best_non_front_free >= 0) return best_non_front_free;
  if (best_non_front_any >= 0) return best_non_front_any;
  if (front_index >= 0 && front_index < slot_count) {
    return (front_index + 1) % slot_count;
  }
  return 0;
}

}  // namespace vexumi
