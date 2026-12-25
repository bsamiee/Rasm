#pragma once

#include "../../shading/hash.h"
#include "../../shading/noise.h"
#include "../../shading/parameter.h"
#include "../../shading/primitives.h"

#ifdef __METAL_VERSION__
#include "../../shading/distortion.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { wave_count_limit = 64, pole_count_limit = 8 };

#ifdef __METAL_VERSION__
constexpr constant float relief_slope_gain = 8.0F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Displacement_code : uint32_t { displacement_code_twirl, displacement_code_bulge, displacement_code_wave, displacement_code_turbulence, displacement_code_kaleidoscope, displacement_code_poles } Displacement_code;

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

typedef struct Pole {
    packed_float2 position MEANING("Place from the center in short sides of the picture");
    float strength MEANING("Pull at one core radius in short sides, below 0 a push");
    float circulation MEANING("Turn around the pole at one core radius in short sides");
    float exponent PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Power of distance by which both fall, 1 as around a line and 2 as around a charge");
    float core MEANING("Radius in short sides within which both level off");
} Pole;

typedef struct Poles {
    uint32_t count;
    Pole poles[pole_count_limit];
} Poles;

static_assert(sizeof(Pose_shake_parameters) == 56U && alignof(Pose_shake_parameters) == 4U);
static_assert(sizeof(Twirl_parameters) == 20U && alignof(Twirl_parameters) == 4U);
static_assert(sizeof(Bulge_parameters) == 16U && alignof(Bulge_parameters) == 4U);
static_assert(sizeof(Wave_parameters) == 68U && alignof(Wave_parameters) == 4U);
static_assert(sizeof(Turbulence_parameters) == 124U && alignof(Turbulence_parameters) == 4U);
static_assert(sizeof(Kaleidoscope_parameters) == 12U && alignof(Kaleidoscope_parameters) == 4U);
static_assert(sizeof(Pole) == 24U && sizeof(Poles) == 196U && alignof(Poles) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
template <typename Height>
[[gnu::always_inline]] static inline auto relief_slope(const Height height, const float2 point, const float step) -> float2 {
    const float2 diagonal = float2(1.0F, -1.0F);
    return 2.0F * central_difference(height, point, step) + (height(point + step) - height(point - step)) + diagonal * (height(point + step * diagonal) - height(point - step * diagonal));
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
    const int count = metal::min(wave.count, int(wave_count_limit));
    const float reach = rings || wave.decay > 0.0F ? metal::fast::length(offset) : 0.0F;
    const auto banded = [&](const int index) -> float4 {
        const float2 direction = bearing(wave.direction + wave.spread * (float(index) - float(count - 1) / 2.0F) / float(metal::max(count - 1, 1)));
        return float4(direction * float2(1.0F, -1.0F), -direction.yx);
    };
    const auto rippled = [&]() __attribute__((always_inline)) {
        const uint field = seeded(wave.seed);
        const float2 spoke = safe_normalize(offset);
        const float4 ring = rings ? float4(spoke, rotation(-wave.turn) * spoke) : float4(0.0F);
        const float2 sum = fold(Steps<uint(wave_count_limit)>(uint(count)), float2(0.0F), [&](const uint index, const float2 held) {
            const float4 draw = unit_draws(int4(0), branch(field, index));
            const float4 frame = rings ? ring : banded(int(index));
            const float wavelength = metal::mix(wave.wavelength.x, wave.wavelength.y, draw.x);
            const float phase = safe_div(metal::dot(offset, frame.xy), wavelength) + draw.z + wave.shift;
            const float crest = 2.0F * wave_level(wave.profile, phase) - 1.0F;
            const float center = rings ? smootherstep(metal::saturate(safe_div(2.0F * reach, metal::abs(wavelength)))) : 1.0F;
            return held + frame.zw * (crest * center * metal::mix(wave.amplitude.x, wave.amplitude.y, draw.y));
        });
        return offset + float2(wave.amount) * sum * (rings ? 1.0F - reach / wave.radius : 1.0F) * metal::fast::exp(-reach * wave.decay) / float(count);
    };
    return count <= 0 || (rings && reach >= wave.radius) ? offset : rippled();
}

static inline auto displaced(const float2 offset, const Turbulence_parameters turbulence) -> float2 { return turbulent(offset, turbulence.source, turbulence.seed, turbulence.amount); }

static inline auto displaced(const float2 offset, const Kaleidoscope_parameters kaleidoscope) -> float2 {
    const auto mirrored = [&] {
        const float period = math_tau / float(kaleidoscope.count);
        const float axis = coordinate_remainder(kaleidoscope.rotation, math_tau) + 0.5F * period;
        const float phase = metal::abs(coordinate_remainder(metal::precise::atan2(-offset.y, offset.x) - axis, period));
        return bearing(metal::min(phase, period - phase) - axis) * metal::length(offset) / kaleidoscope.zoom;
    };
    return kaleidoscope.count > 0 && kaleidoscope.zoom > 0.0F ? mirrored() : offset;
}

static inline auto displaced(const float2 offset, const Poles field) -> float2 {
    return fold(Steps<uint(pole_count_limit)>(field.count), offset, [&](const uint index, const float2 held) {
        const Pole pole = field.poles[index];
        const float2 toward = float2(pole.position) - offset;
        const float distance = metal::max(metal::length(toward), pole.core);
        const float2 along = toward / metal::max(distance, FLT_MIN);
        return held - metal::pow(pole.core / metal::max(distance, FLT_MIN), pole.exponent) * (pole.strength * along + pole.circulation * float2(-along.y, along.x));
    });
}

template <typename Field>
static inline auto displaced(const float2 point, const float2 center, const float side, const Field field) -> float2 {
    const float2 offset = (point - center) / side;
    return point + side * (displaced(offset, field) - offset);
}

static inline auto shaken_point(const float2 at, const float2 extent, const Pose_shake_parameters shake, const float time) -> float2 {
    const uint field = seeded(shake.seed);
    const auto channel = [&](const uint lane, const float rate) {
        const uint key = branch(field, lane);
        return fbm(time * rate + unit_draws(int4(0), key).x, shake.octaves, key);
    };
    const auto band = [&](const uint first, const float rate) { return float4(channel(first, rate), channel(first + 1U, rate), channel(first + 2U, rate), channel(first + 3U, rate)); };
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
