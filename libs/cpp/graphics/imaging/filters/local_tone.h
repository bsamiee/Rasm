#pragma once

#include "graphics/imaging/color/luminance.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { local_tone_references = 64U, local_tone_levels = 14U, tone_curve_bins = 256U, airlight_side = 32U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Tone_equalization {
    float darkest MEANING("Stops from the pivot where the histogram starts");
    float range MEANING("Stops the histogram spans");
    float limit MEANING("Greatest gain in contrast");
    float amount MEANING("Share of the equalized level taken, where 0 leaves the picture alone");
    uint32_t columns MEANING("Areas across, each with a curve of its own");
    uint32_t rows MEANING("Areas down");
} Tone_equalization;

typedef struct Haze {
    packed_float3 air MEANING("Light of the air, where none is measured");
    uint32_t measured_air MEANING("1 reads the air measured from the picture");
    float strength MEANING("Share of the haze removed, where negative values add haze");
    float minimum_transmission MEANING("Least share of a surface's light that counts as seen, which holds noise back");
    float air_tolerance MEANING("Difference from the air below which a texel is sky and keeps its light");
    uint32_t veil_level MEANING("Level of the pyramid whose texels of like light share one haze, 0 to take a given veil as it is");
    float veil_power MEANING("Exponent of the mean that finds the clearest texel, where 1 is the plain mean");
    float spread MEANING("Share of the short side over which measured air keeps its color");
    float selectivity MEANING("How strongly the brightest, clearest air sets the color");
    float smoothness MEANING("Stops of texture at which a cell counts as a surface and not as air");
    float clipping MEANING("Light at which a channel stops recording");
} Haze;

typedef struct Local_tone {
    Light_weights light;
    float pivot MEANING("Middle gray as the logarithm of light, where shadows end and highlights start");
    packed_float2 contrast MEANING("Contrast of areas in shadows and in highlights, where 1 leaves it alone");
    packed_float2 lift MEANING("Stops added to shadows and to highlights");
    float reach MEANING("Stops from the pivot to half of the lift");
    packed_float2 detail MEANING("Share of the gain on detail that the deepest shadows and the brightest highlights take");
    float edge MEANING("Stops of contrast above which a change of light is an edge and stays");
    float noise MEANING("Contrast of grain at the pivot in stops, which gets no gain");
    float first_reference MEANING("Stops from the pivot to the darkest reference level");
    float reference_spacing MEANING("Stops between reference levels, at most the contrast of an edge");
    uint32_t references MEANING("Reference levels");
    uint32_t levels MEANING("Levels of the pyramid bound, each half the size of the one before");
    uint32_t base MEANING("Level that decides which area a texel belongs to for the tone curve, 0 for each texel alone");
    Tone_equalization equalization;
    Haze haze;
} Local_tone;

typedef struct Depth_veil {
    float density MEANING("Extinction for each unit of distance");
} Depth_veil;

typedef struct Nearby_tone {
    Local_tone tone;
    float radius MEANING("Reach of the surround in the units of the place");
    float gain MEANING("Gain on detail smaller than the surround, where 0 leaves it alone and -1 removes it");
} Nearby_tone;

static_assert(sizeof(Tone_equalization) == 24U && alignof(Tone_equalization) == 4U);
static_assert(sizeof(Haze) == 52U && alignof(Haze) == 4U);
static_assert(sizeof(Local_tone) == 148U && alignof(Local_tone) == 4U);
static_assert(sizeof(Depth_veil) == 4U && alignof(Depth_veil) == 4U);
static_assert(sizeof(Nearby_tone) == 156U && alignof(Nearby_tone) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
namespace toning {

// --- [REFERENCES]

struct Place {
    uint low;
    float share;
};

static inline auto reference_count(const Local_tone tone) -> uint { return metal::clamp(tone.references, 2U, uint(local_tone_references)); }

static inline auto base_slices(const Local_tone tone) -> uint { return reference_count(tone) / 4U + 1U; }

static inline auto reference_place(const float level, const Local_tone tone) -> Place {
    const uint last = reference_count(tone) - 1U;
    const float place = metal::clamp((level - tone.first_reference) / tone.reference_spacing, 0.0F, float(last));
    const uint low = metal::min(uint(place), last - 1U);
    return {low, place - float(low)};
}

static inline auto level_of(const float4 color, const Local_tone tone) -> float {
    const float brightest = metal::fma(float(reference_count(tone) - 1U), tone.reference_spacing, tone.first_reference);
    return metal::clamp(tone.light.stops(color) - tone.pivot, tone.first_reference, brightest);
}

template <typename T>
static inline auto pulled(const T offset, const float edge) -> T {
    const T squared = offset * offset / (edge * edge);
    return offset * metal::exp(-0.5F * squared * squared);
}

// --- [TONE]

static inline auto extremity(const float level, const Local_tone tone) -> float { return level * level / (level * level + tone.reach * tone.reach); }

static inline auto tone_change(const float base, const Local_tone tone) -> float {
    const bool dark = base < 0.0F;
    return ((dark ? tone.contrast.x : tone.contrast.y) - 1.0F) * base + (dark ? tone.lift.x : tone.lift.y) * extremity(base, tone);
}

static inline auto kept_detail(const float band, const float level, const uint octave, const Local_tone tone) -> float {
    const float squared = band * band;
    const float grain = tone.noise * tone.noise * metal::exp2(-level - 2.0F * float(octave));
    return band * squared / (squared + grain + FLT_MIN) * metal::mix(1.0F, level < 0.0F ? tone.detail.x : tone.detail.y, extremity(level, tone));
}

template <typename Tap>
[[gnu::always_inline]] static inline auto viewed(const float4 color, const Nearby_tone record, const Tap tap) -> float4 {
    const Local_tone tone = record.tone;
    const float level = level_of(color, tone);
    constexpr uint taps = 16U;
    const float2 sum = fold(Steps<taps>(), float2(0.0F, 1.0F), [&](const uint index, const float2 held) {
        const float4 seen = tap(record.radius * fibonacci_point(index, taps).disc());
        return held + metal::saturate(seen.a) * float2(pulled(level_of(seen, tone) - level, tone.edge), 1.0F);
    });
    const float base = sum.x / sum.y;
    return float4(color.rgb * metal::exp2(tone_change(level + base, tone) + record.gain * kept_detail(-base, level, 0U, tone)), color.a);
}

// --- [HAZE]

static inline auto least_transmission(const float3 rgb, const float3 air) -> float {
    const float3 relative = rgb / metal::max(air, FLT_MIN);
    return metal::min(metal::abs(1.0F - metal::min3(relative.r, relative.g, relative.b)), 1.0F);
}

static inline auto dehazed(const float4 source, const float transmission, const float3 air, const Haze haze) -> float4 {
    const auto recovered = [&] {
        const float3 veil = translucency(source.a) * air;
        const float3 offset = source.rgb - veil;
        const float3 relative = metal::abs(offset) / metal::max(veil, FLT_MIN);
        const float distance = metal::max3(relative.r, relative.g, relative.b);
        const float passed = metal::saturate(metal::max(transmission, haze.minimum_transmission) * metal::max(safe_div(haze.air_tolerance, distance, 1.0F), 1.0F));
        const float3 clear = metal::fma(offset, float3(metal::powr(passed, -haze.strength) - 1.0F), source.rgb);
        return float4(metal::max(clear, metal::min(0.0F, source.rgb)), source.a);
    };
    return source.a > 0.0F && transmission < 1.0F ? recovered() : source;
}

}
#endif
