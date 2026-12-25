#pragma once

#include "dehazing.h"
#include "../../shading/parameter.h"
#include "../../shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { local_tone_references = 64U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Local_tone {
    packed_float3 luminance MEANING("Share of each channel in luminance");
    float pivot MEANING("Middle gray as the logarithm of luminance, where shadows end and highlights start");
    packed_float2 contrast MEANING("Contrast of large areas in shadows and in highlights, where 1 leaves it alone");
    packed_float2 lift MEANING("Stops added to shadows and to highlights");
    float reach MEANING("Stops from the pivot to half of the lift");
    packed_float2 detail MEANING("Share of the gain that shadows and highlights take");
    float edge MEANING("Stops of contrast above which a change of light is an edge and stays");
    float noise MEANING("Contrast of grain at the pivot in stops, which gets no gain");
    float first_reference MEANING("Stops from the pivot to the darkest reference level");
    float reference_spacing MEANING("Stops between reference levels");
    uint32_t references MEANING("Reference levels");
    float gain MEANING("Gain on the detail of this level, where 0 leaves it alone and -1 removes it");
    uint32_t coarsest MEANING("1 on the last level");
    uint32_t measured_air MEANING("1 reads the air from the measured picture");
    uint32_t veil_level MEANING("Level of the pyramid whose texels share one haze");
    float veil_power MEANING("Exponent of the mean that finds the clearest texel, where 1 is the plain mean");
    Haze haze;
} Local_tone;

typedef struct Nearby_tone {
    Local_tone tone;
    float radius MEANING("Reach of the surround in the units of the place");
} Nearby_tone;

static_assert(sizeof(Local_tone) == 108U && alignof(Local_tone) == 4U);
static_assert(sizeof(Nearby_tone) == 112U && alignof(Nearby_tone) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
namespace toning {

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

template <typename Tap>
static inline auto nearby(const float level, const Nearby_tone record, const Tap tap) -> float {
    constexpr uint rings = 4U;
    const float2 detail = fold(Steps<rings>(), float2(0.0F), [&](const uint ring, const float2 held) {
        const float2 arm = record.radius * metal::sqrt((float(ring) + 0.5F) / float(rings)) * bearing(float(ring) * math_golden_angle);
        const float2 turned(-arm.y, arm.x);
        const metal::float2x4 seen = metal::transpose(metal::float4x2(tap(arm), tap(turned), tap(-arm), tap(-turned)));
        return held + float2(metal::dot(remapped(seen[0], level, record.tone).detail, seen[1]), metal::dot(seen[1], float4(1.0F)));
    });
    return tone_change(level, record.tone) - record.tone.gain * safe_div(detail.x, detail.y);
}

}
#endif
