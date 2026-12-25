#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto reserved(device metal::atomic_uint& used, const uint wanted) -> uint {
    const uint total = metal::simd_sum(wanted);
    const uint rank = metal::simd_prefix_exclusive_sum(wanted);
    const bool claims = metal::simd_is_first() && total > 0U;
    return metal::simd_broadcast_first(claims ? metal::atomic_fetch_add_explicit(&used, total, metal::memory_order_relaxed) : 0U) + rank;
}
#endif
