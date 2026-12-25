#pragma once

#include "domain.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { relief_footprint = 32 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Height_normals {
    packed_float2 texel_size;
    metal_wrap_mode_code across;
    metal_wrap_mode_code down;
} Height_normals;

typedef struct Relief_statistics {
    float mean;
    float minimum;
    float maximum;
    float variance;
} Relief_statistics;

typedef struct Relief_level {
    uint32_t reduced MEANING("1 where the source already holds mean, least, most and variance");
    uint32_t channel MEANING("Channel measured, 0 to 3");
} Relief_level;

typedef struct Relief_relaxation {
    Relief_domain domain;
    float relaxation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the disagreement removed per pass") USUAL(0.6F, 0.9F);
} Relief_relaxation;

static_assert(sizeof(Height_normals) == 16U && alignof(Height_normals) == 4U);
static_assert(sizeof(Relief_statistics) == 16U && alignof(Relief_statistics) == 4U);
static_assert(sizeof(Relief_level) == 8U && alignof(Relief_level) == 4U);
static_assert(sizeof(Relief_relaxation) == 20U && alignof(Relief_relaxation) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

static inline auto statistics_of(const float4 stored, const Relief_level level) -> Relief_statistics {
    const float own = stored[level.channel & 3U];
    return level.reduced != 0U ? Relief_statistics{stored.x, stored.y, stored.z, stored.w} : Relief_statistics{own, own, own, 0.0F};
}

template <typename State, typename Step>
static inline auto fold_footprint(const uint2 pixel, const uint2 target, const uint2 source, const State initial, const Step step) -> State {
    const float2 ratio = float2(source) / float2(target);
    const float2 extent = metal::min(ratio, float(relief_footprint - 1));
    const float2 low = shading::sample_position(pixel) * ratio - 0.5F * extent;
    const float2 high = low + extent;
    const uint2 first = uint2(low);
    const uint2 count = uint2(metal::ceil(high)) - first;
    return fold(Steps<relief_footprint * relief_footprint>(count.x * count.y), initial, [&](const uint index, const State held) {
        const uint2 at = first + uint2(index % count.x, index / count.x);
        const float2 covered = (metal::min(high, float2(at + 1U)) - metal::max(low, float2(at))) / extent;
        return metal::all(covered > 0.0F && at < source) ? step(at, covered.x * covered.y, held) : held;
    });
}

template <typename Read>
static inline auto pooled(const uint2 pixel, const uint2 target, const uint2 source, const Read read) -> Relief_statistics {
    struct Pool {
        float3 moments;
        float2 range;
    };

    const float center = read((2U * pixel + 1U) * source / (2U * target)).mean;
    const float origin = present(center) ? center : 0.0F;
    const auto [moments, range] = fold_footprint(pixel, target, source, Pool{float3(0.0F), float2(INFINITY, -INFINITY)}, [&](const uint2 at, const float share, const Pool held) {
        const Relief_statistics part = read(at);
        const float offset = part.mean - origin;
        const float3 counted = share * float3(1.0F, offset, part.variance + offset * offset);
        return present(offset) ? Pool{held.moments + counted, float2(metal::min(held.range.x, part.minimum), metal::max(held.range.y, part.maximum))} : held;
    });
    const float2 mean = moments.yz / moments.x;
    return {origin + mean.x, range.x, range.y, metal::max(0.0F, mean.y - mean.x * mean.x)};
}

#endif
