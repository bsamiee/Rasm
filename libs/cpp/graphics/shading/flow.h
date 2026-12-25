#pragma once

#include "parameter.h"
#include "primitives.h"
#ifdef __METAL_VERSION__
#include "color.h"
#include "geometry.h"
#include "random/sequences.h"
#include "sampling.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { metal_motion_most_taps = 256, metal_motion_most_tile = 64, metal_motion_most_neighbors = 32 };

#ifdef __METAL_VERSION__
namespace shading {

constexpr metal::sampler flow_linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
constexpr metal::sampler flow_nearest(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::nearest);

}
#endif

// --- [TYPES] ---------------------------------------------------------------------------

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

typedef struct metal_depth_range {
    float discontinuity;
    float clear_value;
    float direction;
} metal_depth_range;

typedef struct metal_shutter {
    float exposure MEANING("Seconds from the first light to the last");
    float interval MEANING("Seconds between the two moments a motion vector joins");
    float opening MEANING("Share of the exposure the blades take to open, 0 for an electronic shutter");
    float closing MEANING("Share of the exposure the blades take to close");
    float phase MEANING("Exposures from the pictured moment to the middle of the exposure, -0.5 to end on it");
    packed_float2 readout MEANING("Seconds from the first column and row to the last, 0 for a global shutter");

#ifdef __METAL_VERSION__
    auto opened(const float light) const -> float {
        const float2 ramps = metal::saturate(float2(opening, closing));
        const float2 blades = ramps / metal::max(ramps.x + ramps.y, 1.0F);
        const float2 gathered = (1.0F - 0.5F * (blades.x + blades.y)) * float2(light, 1.0F - light);
        return gathered.x < 0.5F * blades.x   ? metal::sqrt(2.0F * blades.x * gathered.x)
               : gathered.y < 0.5F * blades.y ? 1.0F - metal::sqrt(2.0F * blades.y * gathered.y)
                                              : gathered.x + 0.5F * blades.x;
    }

    auto operator()(const float light, const float2 place) const -> float {
        return (exposure * (opened(light) - 0.5F + phase) + metal::dot(float2(readout), place - 0.5F)) / interval;
    }

    auto reach() const -> float { return (exposure * (0.5F + metal::abs(phase)) + 0.5F * (metal::abs(readout[0]) + metal::abs(readout[1]))) / interval; }
#endif
} metal_shutter;

typedef struct metal_motion_blur {
    metal_shutter shutter;
    float reach PARAMETER("px", 0.0F, INFINITY, "Farthest a point moves from its pictured place, at most 32 tiles");
    uint32_t taps PARAMETER("1", 1, metal_motion_most_taps, "Most moments of the exposure a pixel looks at") USUAL(8, 64);
    uint32_t tile PARAMETER("px", 1, metal_motion_most_tile, "Side of the tiles that hold the fastest motion") USUAL(8, 64);
    uint32_t frame;
} metal_motion_blur;

static_assert(sizeof(metal_depth_range) == 12U && alignof(metal_depth_range) == 4U);
static_assert(__builtin_offsetof(metal_depth_range, discontinuity) == 0U && __builtin_offsetof(metal_depth_range, direction) == 8U);
static_assert(sizeof(metal_shutter) == 28U && alignof(metal_shutter) == 4U);
static_assert(__builtin_offsetof(metal_shutter, exposure) == 0U && __builtin_offsetof(metal_shutter, readout) == 20U);
static_assert(sizeof(metal_motion_blur) == 44U && alignof(metal_motion_blur) == 4U);
static_assert(__builtin_offsetof(metal_motion_blur, reach) == 28U && __builtin_offsetof(metal_motion_blur, frame) == 40U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__
namespace shading {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Depth>
static inline auto flow_distance(const Depth depth, const float2 at) -> float {
    const float distance = depth(at);
    return depth.metric() && !depth.covers(distance) ? INFINITY : distance;
}

// --- [VELOCITY]

template <typename Depth, typename Project>
static inline auto flow_camera_velocity(const Depth depth, const uint2 id, const Project projected) -> float4 {
#pragma METAL fp math_mode(safe)
    const float2 at = sample_position(id);
    const float center = depth(at);
    const auto motion = [&] {
        const float3 previous = projected(depth.extent(), at, center);
        return present(previous) ? float4(previous.xy - at, 1.0F, previous.z) : float4(0.0F);
    };
    return depth.covers(center) || depth.metric() ? motion() : float4(0.0F);
}

static inline auto flow_tile_position(const uint2 tile, const uint index, const uint side) -> uint2 { return tile * side + uint2(index % side, index / side); }

static inline auto flow_camera_maximum(const metal::texture2d<float, metal::access::read> velocity, const metal_motion_blur record, const uint2 id, const uint lane, const uint lanes) -> float4 {
    const uint2 extent = texture_extent(velocity);
    const uint texels = record.tile * record.tile;
    return fold(Steps<metal_motion_most_tile * metal_motion_most_tile>((texels + lanes - 1U - metal::min(lane, texels)) / lanes), float4(0.0F), [&](const uint step, const float4 held) __attribute__((always_inline)) {
        const uint texel = lane + step * lanes;
        const uint2 at = flow_tile_position(id, texel, record.tile);
        const float4 candidate = metal::all(at < extent) ? float4(velocity.read(at).xyz, float(texel)) : float4(0.0F);
        return candidate.z > 0.0F && metal::length_squared(candidate.xy) > metal::length_squared(held.xy) ? candidate : held;
    });
}

template <typename Depth>
static inline auto flow_camera_peak(const Depth depth, const uint2 id, const uint side, const float4 chosen) -> float4 {
    return float4(chosen.xy, flow_distance(depth, sample_position(flow_tile_position(id, uint(chosen.w), side))), chosen.z);
}

// --- [RECONSTRUCTION]

struct Seen {
    float4 color;
    float distance;
    float share;
};

template <typename Depth>
struct Moving_picture {
    metal::texture2d<float> source;
    metal::texture2d<float, metal::access::read> velocity;
    metal::texture2d<float, metal::access::read> maximum;
    Depth depth;
    float reach;
    float span;
    uint tile;

    auto farthest() const -> float { return metal::min(reach, float(tile * uint(metal_motion_most_neighbors))); }

    auto bounded(const float2 motion) const -> float2 { return motion * metal::min(1.0F, farthest() / metal::max(metal::length(motion) * span, FLT_MIN)); }

    auto nearer(const float first, const float second) const -> int {
        const float gap = metal::isfinite(first) || metal::isfinite(second) ? (second - first) * depth.range.direction : 0.0F;
        return int(gap > depth.range.discontinuity) - int(gap < -depth.range.discontinuity);
    }

    auto passing(const float2 at, const float2 own) const -> float2 {
        const float center = flow_distance(depth, at);
        const float2 last = float2(texture_extent(maximum) - 1U);
        const auto tile_at = [&](const float2 p) { return uint2(metal::clamp(metal::floor(p / float(tile)), float2(0.0F), last)); };
        constexpr uint widest = 2U * uint(metal_motion_most_neighbors) + 4U;
        const uint2 first = tile_at(at - farthest() - 1.0F);
        const uint2 window = tile_at(at + farthest() + 1.0F) - first + 1U;
        return fold(Steps<widest * widest>(window.x * window.y), own, [&](const uint index, const float2 held) {
            const uint2 place = first + uint2(index % window.x, index / window.x);
            const float4 candidate = maximum.read(place);
            const float2 moved = bounded(candidate.xy);
            const float2 low = float2(place * tile);
            const float2 beyond = metal::abs(at - metal::clamp(at, low, low + float(tile)));
            const bool crosses = metal::all(beyond <= metal::abs(moved) * span + 1.0F);
            return candidate.w > 0.0F && crosses && metal::length_squared(moved - own) > metal::length_squared(held - own) && nearer(center, candidate.z) <= 0 ? moved : held;
        });
    }

    auto along(const float2 at, const float2 motion, const float moment) const -> Seen {
        const float2 p = metal::clamp(at + motion * moment, 0.5F, float2(texture_extent(velocity)) - 0.5F);
        const float3 moved = velocity.read(uint2(p)).xyz;
        const float share = metal::max(moved.z, float(HALF_EPSILON)) * (1.0F - metal::smoothstep(0.5F, 1.5F, metal::length(p - bounded(moved.xy) * moment - at)));
        const float distance = flow_distance(depth, p);
        return {source.sample(flow_linear, share < 0.5F && nearer(distance, flow_distance(depth, at)) > 0 ? at : p), distance, share};
    }

    auto seen(const float2 at, const float2 own, const float2 other, const float moment) const -> Seen {
        const Seen moving = along(at, other, moment);
        const Seen still = along(at, own, moment);
        const bool hidden = nearer(moving.distance, still.distance) < 0;
        const Seen over = hidden ? still : moving;
        const Seen under = hidden ? moving : still;
        return {metal::mix(under.color, over.color, over.share), over.share > 0.5F ? over.distance : under.distance, metal::max(over.share, under.share)};
    }

    auto seen(const float2 at, const float moment) const -> Seen {
        const float2 own = bounded(velocity.read(uint2(at)).xy);
        return seen(at, own, passing(at, own), moment);
    }
};

template <typename Depth>
static inline auto flow_camera_blur(const metal::texture2d<float> source,
    const metal::texture2d<float, metal::access::read> velocity,
    const metal::texture2d<float, metal::access::read> maximum,
    const Depth depth,
    const metal_motion_blur record,
    const uint2 id) -> float4 {
#pragma METAL fp math_mode(safe)
    const Moving_picture<Depth> picture{source, velocity, maximum, depth, record.reach, record.shutter.reach(), record.tile};
    const float2 at = sample_position(id);
    const float2 own = picture.bounded(velocity.read(id).xy);
    const float2 other = picture.passing(at, own);
    const float longest = metal::max(metal::length(own), metal::length(other));
    const auto blurred = [&] {
        const Steps<metal_motion_most_taps> steps(metal::clamp(metal::ceil(record.shutter.exposure / record.shutter.interval * longest), 1.0F, float(record.taps)));
        const float offset = sample_sequence(id, record.frame, 0U)(0U).square.x;
        const float4 sum = fold(steps, float4(0.0F), [&](const uint step, const float4 held) {
            return held + picture.seen(at, own, other, record.shutter((float(step) + offset) / float(steps.count), at / float2(texture_extent(velocity)))).color;
        });
        return sum / float(steps.count);
    };
    return record.taps > 1U && picture.span > 0.0F && longest > 0.0F ? blurred() : source.sample(flow_nearest, at);
}

}

#endif
