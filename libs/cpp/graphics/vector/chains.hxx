#pragma once

#include "data/parameters/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/reduction.h"
#else
#include <cstdint>
#endif

// --- [VALUES] --------------------------------------------------------------------------

CONSTANT uint32_t chain_length_block MEANING("Joints one thread adds up") = 64U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Chain_link {
    uint32_t before MEANING("Twice the number of the piece before this one, and 1 more where it is passed from its end to its start. vector_none where a chain begins");
    uint32_t after MEANING("The piece after this one, numbered the same way. vector_none where a chain ends");
};

struct Chain_place {
    uint32_t contour MEANING("vector_none where the contours had no room");
    uint32_t place MEANING("Twice the place among all pieces in the order of their contours, and 1 more for a piece passed from its end to its start");
};

struct Chain_count {
    uint32_t held MEANING("Rows to dispatch, 0 when the whole result does not fit");
    uint32_t needed;
};

static_assert(sizeof(Chain_link) == 8U && sizeof(Chain_place) == 8U && sizeof(Chain_count) == 8U);

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint chain_restart = 1U << 31U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Path_length {
    float length;
    bool restarted;

    static auto distance(const float3 from, const float3 to) -> float {
#pragma METAL fp math_mode(safe)
        const float3 delta = metal::abs(to - from);
        const float extent = metal::max3(delta.x, delta.y, delta.z);
        const float direct = metal::length(delta);
        return extent > 0.0F && metal::isfinite(extent) && (direct <= 0.0F || !metal::isfinite(direct)) ? extent * metal::length(delta / extent) : direct;
    }

    static auto of(const uint stored) -> Path_length { return {as_type<float>(stored & ~chain_restart), (stored & chain_restart) != 0U}; }

    auto stored() const thread -> uint { return (as_type<uint>(length) & ~chain_restart) | (restarted ? chain_restart : 0U); }

    auto then(const Path_length next) const thread -> Path_length { return {next.restarted ? next.length : length + next.length, restarted || next.restarted}; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Each stride adds at most UINT32_MAX, so every wrap decreases the sum across one stride") static inline auto wrapped_sum(const device uint* const sums, const uint count, const uint stride)
    -> bool {
    const auto wrapped = [&](const uint interval, const bool found) {
        const uint first = (interval + 1U) * stride;
        return found || sums[first] > sums[metal::min(count, metal::addsat(first, stride))];
    };
    return count > stride && metal::simd_any(fold_share<0x7FFFFFFFU>((count - 1U) / stride, Worker::active(), false, wrapped));
}

#endif
