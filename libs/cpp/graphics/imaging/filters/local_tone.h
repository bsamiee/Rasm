#pragma once

#include "graphics/imaging/filters/dehazing.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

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
#include "graphics/shading/sampling.h"

namespace toning {

static inline auto reference_count(const Local_tone tone) -> uint { return metal::min(metal::max(tone.references, 2U), uint(local_tone_references)); }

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

template <typename T>
struct Remapped {
    T tone;
    T detail;
    T nearness;
};

template <typename T>
static inline auto remapped(const T levels, const float reference, const Local_tone tone) -> Remapped<T> {
    const T difference = levels - reference;
    const T squared = difference * difference;
    const T steepness = squared / (tone.edge * tone.edge);
    const T falloff = 1.0F / (1.0F + steepness);
    const T nearness = falloff * falloff;
    const float grain = tone.noise * tone.noise * metal::exp2(-reference);
    const float kept = reference < 0.0F ? tone.detail.x : tone.detail.y;
    return {tone_change(levels - difference * metal::exp(-0.5F * steepness), tone), kept * difference * nearness * squared / (squared + grain + FLT_MIN), nearness};
}

template <typename Tap>
static inline auto nearby(const float level, const Nearby_tone record, const Tap tap) -> float {
    const auto disc = disc_taps(Steps<16U>(), [&](const float share) { return record.radius * metal::sqrt(share); });
    const float2 detail = disc(float2(0.0F), [&](const float2 offset, const float2 held) {
        const float2 seen = tap(offset);
        return held + seen.y * float2(remapped(seen.x, level, record.tone).detail, 1.0F);
    });
    return tone_change(level, record.tone) - record.tone.gain * safe_div(detail.x, detail.y);
}

}
#endif
