#pragma once

#include "../../shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color.h"
#include "graphics/shading/sampling.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { local_tone_references = 64U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Guide_light {
    packed_float3 luminance;
    uint32_t external;
} Guide_light;

typedef struct Guided_average {
    uint32_t radius;
    uint32_t column;
    float tolerance;
} Guided_average;

typedef struct Airlight {
    float spread;
    float selectivity;
    float smoothness;
    float clipping;
} Airlight;

typedef struct Depth_haze {
    packed_float3 air;
    float density;
} Depth_haze;

typedef struct Haze {
    packed_float3 air;
    float strength;
    float minimum_transmission;
    float air_tolerance;
} Haze;

typedef struct Local_tone {
    packed_float3 luminance;
    float pivot;
    packed_float2 contrast;
    packed_float2 lift;
    float reach;
    packed_float2 detail;
    float edge;
    float noise;
    float first_reference;
    float reference_spacing;
    uint32_t references;
    float gain;
    uint32_t coarsest;
    uint32_t measured_air;
    uint32_t veil_level;
    float veil_power;
    Haze haze;
} Local_tone;

static_assert(sizeof(Guide_light) == 16U && alignof(Guide_light) == 4U);
static_assert(sizeof(Guided_average) == 12U && alignof(Guided_average) == 4U);
static_assert(sizeof(Airlight) == 16U && alignof(Airlight) == 4U);
static_assert(sizeof(Depth_haze) == 16U && alignof(Depth_haze) == 4U);
static_assert(sizeof(Haze) == 24U && alignof(Haze) == 4U);
static_assert(sizeof(Local_tone) == 108U && alignof(Local_tone) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
namespace enhancement {

// --- [HAZE]

static inline auto least_transmission(const float3 rgb, const float3 air) -> float {
    const float3 relative = rgb / metal::max(air, FLT_MIN);
    return metal::min(metal::abs(1.0F - metal::min3(relative.r, relative.g, relative.b)), 1.0F);
}

static inline auto dehazed(const float4 source, const float transmission, const Haze haze) -> float4 {
    const auto recovered = [&] {
        const float3 veil = translucency(source.a) * float3(haze.air);
        const float3 offset = source.rgb - veil;
        const float3 relative = metal::abs(offset) / metal::max(veil, FLT_MIN);
        const float distance = metal::max3(relative.r, relative.g, relative.b);
        const float passed = metal::saturate(metal::max(transmission, haze.minimum_transmission) * metal::max(safe_div(haze.air_tolerance, distance, 1.0F), 1.0F));
        const float3 clear = metal::fma(offset, float3(metal::powr(passed, -haze.strength) - 1.0F), source.rgb);
        return float4(metal::max(clear, metal::min(0.0F, source.rgb)), source.a);
    };
    return source.a > 0.0F && haze.strength != 0.0F && transmission < 1.0F ? recovered() : source;
}

// --- [LOCAL_TONE]

static inline auto reference_count(const Local_tone tone) -> uint { return metal::clamp(tone.references, 2U, uint(local_tone_references)); }

static inline auto reference_pairs(const Local_tone tone) -> uint { return (reference_count(tone) + 1U) / 2U; }

static inline auto reference_level(const uint index, const Local_tone tone) -> float { return metal::fma(float(index), tone.reference_spacing, tone.first_reference); }

static inline auto light_level(const float3 rgb, const Local_tone tone) -> float {
    const float level = metal::log2(metal::max(metal::dot(rgb, float3(tone.luminance)), FLT_MIN)) - tone.pivot;
    return metal::clamp(level, tone.first_reference, reference_level(reference_count(tone) - 1U, tone));
}

template <typename T>
static inline auto tone_change(const T level, const Local_tone tone) -> T {
    const auto dark = level < 0.0F;
    const T squared = level * level;
    const T contrast = metal::select(T(tone.contrast.y), T(tone.contrast.x), dark);
    const T lift = metal::select(T(tone.lift.y), T(tone.lift.x), dark);
    return (contrast - 1.0F) * level + lift * squared / (squared + tone.reach * tone.reach);
}

struct Remapped {
    float4 tone;
    float4 detail;
    float4 nearness;
};

static inline auto remapped(const float4 levels, const float reference, const Local_tone tone) -> Remapped {
    const float4 difference = levels - reference;
    const float4 squared = difference * difference;
    const float4 falloff = 1.0F / (1.0F + squared / (tone.edge * tone.edge));
    const float4 nearness = falloff * falloff;
    const float grain = tone.noise * tone.noise * metal::exp2(-reference);
    const float kept = reference < 0.0F ? tone.detail.x : tone.detail.y;
    return {tone_change(levels - difference * metal::sqrt(falloff), tone), kept * difference * nearness * squared / (squared + grain + FLT_MIN), nearness};
}

}
#endif
