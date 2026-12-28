#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/motion.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/textures.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { relight_most_lights = 256, reprojection_tile_lanes = 32 };

enum { metal_motion_most_taps = 256, metal_motion_most_tile = 64, metal_motion_most_neighbors = 32 };

enum { reprojection_constant_depth_buffer, reprojection_constant_depth_picture };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Relight_lamp {
    packed_float3 place MEANING("Meters in the world, or the direction toward a lamp without a range");
    float range MEANING("Meters to which the lamp shines, 0 for light from one direction");
    packed_float3 radiance;
    float angular_radius MEANING("Half the angle the lamp fills, in radians");
    float shadow_distance MEANING("Meters a shadow is searched, 0 for none");
    float rim MEANING("Share of the light kept for edges that turn away");
} Relight_lamp;

typedef struct Depth_relight {
    shading_camera_view view;
    float discontinuity MEANING("Meters between surfaces that hide one another");
    float shadow_bias MEANING("Meters behind a surface where its shadow starts");
    float roughness;
    float prior_illumination MEANING("Light already in the picture, which albedo is divided by where none is bound");
    uint32_t lights PARAMETER("1", 0, relight_most_lights, "Lamps bound");
    uint32_t has_normals;
    uint32_t has_albedo;
} Depth_relight;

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

    auto operator()(const float light, const float2 place) const -> float { return (exposure * (opened(light) - 0.5F + phase) + metal::dot(float2(readout), place - 0.5F)) / interval; }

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

typedef struct Camera_blur {
    shading_camera_depth depth;
    float discontinuity MEANING("Meters between surfaces that hide one another");
    metal_motion_blur motion;
} Camera_blur;

static_assert(sizeof(Relight_lamp) == 40U && alignof(Relight_lamp) == 4U);
static_assert(sizeof(Depth_relight) == 188U && alignof(Depth_relight) == 4U);
static_assert(sizeof(Camera_blur) == 64U && alignof(Camera_blur) == 4U);
static_assert(sizeof(metal_shutter) == 28U && alignof(metal_shutter) == 4U);
static_assert(__builtin_offsetof(metal_shutter, exposure) == 0U && __builtin_offsetof(metal_shutter, readout) == 20U);
static_assert(sizeof(metal_motion_blur) == 44U && alignof(metal_motion_blur) == 4U);
static_assert(__builtin_offsetof(metal_motion_blur, reach) == 28U && __builtin_offsetof(metal_motion_blur, frame) == 40U);

#ifdef __METAL_VERSION__
namespace shading {

// --- [TRAJECTORY_SAMPLING]

struct Motion_blur_sample {
    float4 color;
    float distance;
    float share;
};

template <typename Depth>
struct Motion_blur_sampler {
    metal::texture2d<float> source;
    metal::texture2d<float, metal::access::read> velocity;
    metal::texture2d<float, metal::access::read> maximum;
    Depth depth;
    float discontinuity;
    float reach;
    float span;
    uint tile;

    auto maximum_displacement() const -> float { return metal::min(reach, float(tile * uint(metal_motion_most_neighbors))); }

    auto clamp_velocity(const float2 motion) const -> float2 { return motion * metal::min(1.0F, maximum_displacement() / metal::max(metal::length(motion) * span, FLT_MIN)); }

    auto compare_depth(const float first, const float second) const -> int {
        const float gap = metal::isfinite(first) || metal::isfinite(second) ? second - first : 0.0F;
        return int(gap > discontinuity) - int(gap < -discontinuity);
    }

    auto find_neighbor_velocity(const float2 at, const float2 center_velocity, const float center) const -> float2 {
        const float2 last = float2(texture_extent(maximum) - 1U);
        const auto tile_at = [&](const float2 p) { return uint2(metal::clamp(metal::floor(p / float(tile)), float2(0.0F), last)); };
        constexpr uint widest = 2U * uint(metal_motion_most_neighbors) + 4U;
        const uint2 first = tile_at(at - maximum_displacement() - 1.0F);
        const uint2 window = tile_at(at + maximum_displacement() + 1.0F) - first + 1U;
        return fold(Steps<widest * widest>(window.x * window.y), center_velocity, [&](const uint index, const float2 held) {
            const uint2 place = first + uint2(index % window.x, index / window.x);
            const float4 candidate = maximum.read(place);
            const auto compared = [&] {
                const float2 moved = clamp_velocity(candidate.xy);
                const float2 low = float2(place * tile);
                const bool crosses = metal::all(metal::abs(at - metal::clamp(at, low, low + float(tile))) <= metal::abs(moved) * span + 1.0F);
                return crosses && metal::length_squared(moved - center_velocity) > metal::length_squared(held - center_velocity) ? moved : held;
            };
            return candidate.w > 0.0F && compare_depth(center, candidate.z) <= 0 ? compared() : held;
        });
    }

    auto sample_trajectory(const float2 at, const float2 motion, const float moment, const float center_depth) const -> Motion_blur_sample {
        const float2 p = metal::clamp(at + motion * moment, 0.5F, float2(texture_extent(velocity)) - 0.5F);
        const float3 moved = velocity.read(uint2(p)).xyz;
        const float share = metal::max(moved.z, float(HALF_EPSILON)) * (1.0F - metal::smoothstep(0.5F, 1.5F, metal::length(p - clamp_velocity(moved.xy) * moment - at)));
        const float distance = depth(p);
        return {source.sample(edge_linear, share < 0.5F && compare_depth(distance, center_depth) > 0 ? at : p), distance, share};
    }

    auto sample(const float2 at, const float2 center_velocity, const float2 neighbor_velocity, const float moment, const float center_depth) const -> Motion_blur_sample {
        const Motion_blur_sample still = sample_trajectory(at, center_velocity, moment, center_depth);
        const auto layered = [&]() -> Motion_blur_sample {
            const Motion_blur_sample moving = sample_trajectory(at, neighbor_velocity, moment, center_depth);
            const bool hidden = compare_depth(moving.distance, still.distance) < 0;
            const Motion_blur_sample over = hidden ? still : moving;
            const Motion_blur_sample under = hidden ? moving : still;
            return {metal::mix(under.color, over.color, over.share), over.share > 0.5F ? over.distance : under.distance, metal::max(over.share, under.share)};
        };
        return metal::all(neighbor_velocity == center_velocity) ? still : layered();
    }

    auto sample(const float2 at, const float moment) const -> Motion_blur_sample {
        const float2 center_velocity = clamp_velocity(velocity.read(uint2(at)).xy);
        const float center_depth = depth(at);
        return sample(at, center_velocity, find_neighbor_velocity(at, center_velocity, center_depth), moment, center_depth);
    }
};

}

#endif
