#pragma once

#include "../../shading/hash.h"
#include "../../shading/noise.h"
#include "../../shading/primitives.h"
#include "../../shading/projections.h"
#include "../../shading/sampling.h"
#include "../../shading/varying.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Coordinate_map_code : uint32_t {
    coordinate_map_code_st_map,
    coordinate_map_code_offsets,
    coordinate_map_code_gradient,
    coordinate_map_code_composed,
    coordinate_map_code_planar,
    coordinate_map_code_reprojection,
    coordinate_map_code_displacement,
    coordinate_map_code_polar,
    coordinate_map_code_shaken
} Coordinate_map_code;

typedef enum Displacement_code : uint32_t { displacement_code_twirl, displacement_code_bulge, displacement_code_wave, displacement_code_turbulence, displacement_code_kaleidoscope } Displacement_code;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Warped_parameters {
    metal_varying_parameters share;
    uint32_t samples;
    uint32_t reserved;
} Warped_parameters;

typedef struct Warp_sample_parameters {
    packed_float4 gains;
} Warp_sample_parameters;

typedef struct Map_parameters {
    Coordinate_map_code kind;
    metal_sampling_code sampling;
    metal_wrap_mode_code across;
    metal_wrap_mode_code down;
    int32_t reach;
} Map_parameters;

typedef struct St_map_map_parameters {
    Map_parameters map;
    metal_table_texture coordinates;
} St_map_map_parameters;

typedef struct Offsets_map_parameters {
    Map_parameters map;
    metal_table_texture plane;
    metal_packed_float4x4 gain;
} Offsets_map_parameters;

typedef struct Gradient_map_parameters {
    Map_parameters map;
    metal_table_texture height;
    metal_packed_float3x2 gain;
    metal_table_texture plane;
    metal_table_texture light;
    float refraction;
    float dispersion;
} Gradient_map_parameters;

typedef struct Planar_map_parameters {
    Map_parameters map;
    metal_packed_float4x4 homography;
} Planar_map_parameters;

typedef struct Reprojection_map_parameters {
    Map_parameters map;
    metal_projection_parameters output;
    metal_projection_parameters input;
    metal_packed_quaternion turn;
    metal_table_texture output_window;
    metal_table_texture input_window;
} Reprojection_map_parameters;

typedef struct Fitted_edges {
    metal_projection_parameters lens;
} Fitted_edges;

typedef struct Displacement_map_parameters {
    Map_parameters map;
    packed_float2 center;
    Displacement_code field;
} Displacement_map_parameters;

typedef struct Polar_map_parameters {
    Map_parameters map;
    uint32_t inverse;
    packed_float2 center;
    float feather;
} Polar_map_parameters;

typedef struct Pose_shake_parameters {
    float rate;
    float sway;
    float tremor;
    float coupling;
    packed_float2 amplitude;
    float rotation;
    float zoom;
    metal_octaves_parameters octaves;
    metal_seed_parameters seed;
} Pose_shake_parameters;

typedef struct Shaken_map_parameters {
    Map_parameters map;
    Pose_shake_parameters shake;
    float time;
    metal_packed_float3x2 motion;
    metal_packed_float3x2 placed;
} Shaken_map_parameters;

typedef struct Twirl_parameters {
    float angle;
    float radius;
    float falloff;
    int32_t arms;
    float arm_offset;
} Twirl_parameters;

typedef struct Bulge_parameters {
    float amount;
    packed_float2 axes;
    float radius;
} Bulge_parameters;

typedef struct Wave_parameters {
    metal_wave_profile_code profile;
    int32_t count;
    packed_float2 wavelength;
    packed_float2 amplitude;
    packed_float2 amount;
    float direction;
    float spread;
    float shift;
    float decay;
    float turn;
    float radius;
    metal_seed_parameters seed;
} Wave_parameters;

typedef struct Turbulence_parameters {
    metal_noise_source_parameters source;
    packed_float2 amount;
    metal_seed_parameters seed;
} Turbulence_parameters;

typedef struct Kaleidoscope_parameters {
    int32_t count;
    float rotation;
    float zoom;
} Kaleidoscope_parameters;

typedef struct St_map_parameters {
    uint32_t width;
    uint32_t height;
} St_map_parameters;

static_assert(sizeof(Warped_parameters) == 24U && alignof(Warped_parameters) == 8U);
static_assert(sizeof(Map_parameters) == 20U && alignof(Map_parameters) == 4U);
static_assert(sizeof(St_map_map_parameters) == 32U && alignof(St_map_map_parameters) == 8U);
static_assert(sizeof(Offsets_map_parameters) == 96U && alignof(Offsets_map_parameters) == 8U);
static_assert(sizeof(Gradient_map_parameters) == 80U && alignof(Gradient_map_parameters) == 8U);
static_assert(sizeof(Planar_map_parameters) == 84U && alignof(Planar_map_parameters) == 4U);
static_assert(sizeof(Reprojection_map_parameters) == 232U && alignof(Reprojection_map_parameters) == 8U);
static_assert(sizeof(Fitted_edges) == 88U && alignof(Fitted_edges) == 4U);
static_assert(sizeof(Displacement_map_parameters) == 32U && alignof(Displacement_map_parameters) == 4U);
static_assert(sizeof(Polar_map_parameters) == 36U && alignof(Polar_map_parameters) == 4U);
static_assert(sizeof(Pose_shake_parameters) == 56U && alignof(Pose_shake_parameters) == 4U);
static_assert(sizeof(Shaken_map_parameters) == 128U && alignof(Shaken_map_parameters) == 4U);
static_assert(sizeof(Wave_parameters) == 68U && alignof(Wave_parameters) == 4U);
static_assert(sizeof(Turbulence_parameters) == 124U && alignof(Turbulence_parameters) == 4U);
static_assert(sizeof(Warp_sample_parameters) == 16U && alignof(Warp_sample_parameters) == 4U);
static_assert(sizeof(Twirl_parameters) == 20U && alignof(Twirl_parameters) == 4U);
static_assert(sizeof(Bulge_parameters) == 16U && alignof(Bulge_parameters) == 4U);
static_assert(sizeof(Kaleidoscope_parameters) == 12U && alignof(Kaleidoscope_parameters) == 4U);
static_assert(sizeof(St_map_parameters) == 8U && alignof(St_map_parameters) == 4U);
static_assert(__builtin_offsetof(Warped_parameters, share) == 0U && __builtin_offsetof(Warped_parameters, samples) == 16U);
static_assert(__builtin_offsetof(St_map_map_parameters, coordinates) == 24U && __builtin_offsetof(Offsets_map_parameters, plane) == 24U);
static_assert(__builtin_offsetof(Gradient_map_parameters, height) == 24U && __builtin_offsetof(Gradient_map_parameters, plane) == 56U);
static_assert(__builtin_offsetof(Reprojection_map_parameters, output_window) == 216U && __builtin_offsetof(Reprojection_map_parameters, input_window) == 224U);

#ifdef __METAL_VERSION__
#include "../../shading/distortion.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Height>
[[gnu::always_inline]] static inline auto relief_slope(const Height height, const float2 point, const float step) -> float2 {
    const float2 diagonal = float2(1.0F, -1.0F);
    return 2.0F * central_difference(height, point, step) + (height(point + step) - height(point - step)) + diagonal * (height(point + step * diagonal) - height(point - step * diagonal));
}

static inline auto planar_point(const metal::float4x4 matrix, const float2 at) -> float3 {
    const float4 moved = matrix * float4(at, 0.0F, 1.0F);
    return moved.w > 0.0F && present(moved) ? float3(moved.xy / moved.w, 1.0F) : float3(at, 0.0F);
}

static inline auto displaced(const float2 offset, const Twirl_parameters twirl) -> float2 {
    const float reach = twirl.radius > 0.0F ? metal::fast::length(offset) / twirl.radius : 1.0F;
    const auto twisted = [&] {
        const float falloff = twirl.falloff > 0.0F ? metal::smoothstep(0.0F, 1.0F, 1.0F - metal::fast::powr(reach, 1.0F / twirl.falloff)) : 1.0F;
        const float arms = twirl.arms == 0 ? 1.0F : 0.5F + 0.5F * metal::cos(float(twirl.arms) * (metal::precise::atan2(-offset.y, offset.x) - twirl.arm_offset));
        return rotation(twirl.angle * falloff * arms) * offset;
    };
    return twirl.angle != 0.0F && reach > 0.0F && reach < 1.0F ? twisted() : offset;
}

static inline auto displaced(const float2 offset, const Bulge_parameters bulge) -> float2 {
    const float2 scaled = offset * float2(bulge.axes);
    const float reach = bulge.radius > 0.0F ? metal::fast::length(scaled) / bulge.radius : 1.0F;
    const auto bent = [&] {
        const float level = bulge.amount >= 0.0F ? metal::mix(reach, M_2_PI_F * metal::fast::asin(reach), bulge.amount) : metal::mix(reach, metal::fast::sinpi(reach / 2.0F), -bulge.amount);
        return offset + scaled * (level / reach - 1.0F);
    };
    return reach > 0.0F && reach < 1.0F ? bent() : offset;
}

static inline auto displaced(const float2 offset, const Wave_parameters wave) -> float2 {
    const bool rings = wave.radius > 0.0F;
    const float reach = rings || wave.decay > 0.0F ? metal::fast::length(offset) : 0.0F;
    const auto banded = [&](const int index) -> float4 {
        const float2 direction = bearing(wave.direction + wave.spread * (float(index) - float(wave.count - 1) / 2.0F) / float(metal::max(wave.count - 1, 1)));
        return float4(direction * float2(1.0F, -1.0F), -direction.yx);
    };
    const auto rippled = [&]() __attribute__((always_inline)) {
        const uint field = seeded(wave.seed);
        const float2 spoke = safe_normalize(offset);
        const float4 ring = rings ? float4(spoke, rotation(-wave.turn) * spoke) : float4(0.0F);
        const float2 sum = fold(0U, uint(wave.count), 1U, float2(0.0F), [&](const uint index, const float2 held) {
            const float4 draw = unit_draws(int4(0), branch(field, index));
            const float4 frame = rings ? ring : banded(int(index));
            const float wavelength = metal::mix(wave.wavelength.x, wave.wavelength.y, draw.x);
            const float phase = safe_div(metal::dot(offset, frame.xy), wavelength) + draw.z + wave.shift;
            const float crest = 2.0F * wave_level(wave.profile, phase) - 1.0F;
            const float center = rings ? smootherstep(metal::saturate(safe_div(2.0F * reach, metal::abs(wavelength)))) : 1.0F;
            return held + frame.zw * (crest * center * metal::mix(wave.amplitude.x, wave.amplitude.y, draw.y));
        });
        return offset + float2(wave.amount) * sum * (rings ? 1.0F - reach / wave.radius : 1.0F) * metal::fast::exp(-reach * wave.decay) / float(wave.count);
    };
    return wave.count <= 0 || (rings && reach >= wave.radius) ? offset : rippled();
}

static inline auto displaced(const float2 offset, const Turbulence_parameters turbulence) -> float2 { return turbulent(offset, turbulence.source, turbulence.seed, turbulence.amount); }

static inline auto kaleidoscope_ray(const float2 offset, const Kaleidoscope_parameters kaleidoscope) -> float2 {
    const float period = math_tau / float(kaleidoscope.count);
    const float axis = coordinate_remainder(kaleidoscope.rotation, math_tau) + period / 2.0F;
    const float phase = metal::abs(coordinate_remainder(metal::precise::atan2(-offset.y, offset.x) - axis, period));
    return bearing(metal::min(phase, period - phase) - axis) * metal::fast::length(offset);
}

static inline auto displaced(const float2 offset, const Kaleidoscope_parameters kaleidoscope) -> float2 {
    return kaleidoscope.count > 0 && kaleidoscope.zoom > 0.0F ? kaleidoscope_ray(offset, kaleidoscope) / kaleidoscope.zoom : offset;
}

static inline auto shaken_point(const float2 at, const float2 extent, const Pose_shake_parameters shake, const float time) -> float2 {
    const uint field = seeded(shake.seed);
    const auto channel = [&](const uint lane, const float rate) __attribute__((always_inline)) {
        const uint key = branch(field, lane);
        return fbm(time * rate + unit_draws(int4(0), key).x, shake.octaves, key);
    };
    const auto band = [&](const uint first, const float rate)
                          __attribute__((always_inline)) { return float4(channel(first, rate), channel(first + 1U, rate), channel(first + 2U, rate), channel(first + 3U, rate)); };
    const auto pose = [&] {
        const float4 sway = shake.tremor < 1.0F || shake.coupling != 0.0F ? band(0U, shake.sway) : float4(0.0F);
        const float4 channels = shake.tremor > 0.0F ? metal::mix(sway, band(4U, shake.rate), shake.tremor) : sway;
        const float angle = shake.rotation * metal::mix(channels.z, sway.x, shake.coupling);
        const float zoom = shake.zoom > 0.0F && shake.zoom != 1.0F ? metal::fast::powr(shake.zoom, channels.w) : 1.0F;
        return float4(float2(shake.amplitude) * metal::min(extent.x, extent.y) * channels.xy, bearing(angle) / zoom);
    };
    const float4 camera = metal::simd_broadcast_first(metal::simd_is_first() ? pose() : float4(0.0F));
    const float2 pivot = 0.5F * extent;
    return rotation(camera.zw) * (at - camera.xy - pivot) + pivot;
}
#endif
