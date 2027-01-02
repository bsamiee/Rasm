#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/imaging/color/measures.h"
#include "graphics/shading/kernel.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/sequences.h"
#else
#include <stddef.h>
#include <stdint.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { imaging_local_tone_references = 64U, imaging_local_tone_levels = 14U, imaging_local_tone_direct_level = 3U, imaging_tone_curve_bins = 256U, imaging_airlight_side = 32U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct imaging_tone_equalization {
    float darkest PARAMETER(parameter_unit_stop, -__FLT_MAX__, __FLT_MAX__, "Stops from the pivot where the histogram starts") USUAL(-10.0F, -4.0F);
    float range PARAMETER(parameter_unit_stop, 0x1p-126F, __FLT_MAX__, "Stops the histogram spans") USUAL(8.0F, 16.0F);
    float limit PARAMETER(parameter_unit_one, 1.0F, __FLT_MAX__, "Greatest gain in contrast") USUAL(1.0F, 8.0F);
    float amount PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Share of the equalized level taken, where 0 leaves the picture alone") USUAL(0.0F, 1.0F);
    uint32_t columns PARAMETER(parameter_unit_one, 1, 64, "Areas across, each with a curve of its own") USUAL(4, 16);
    uint32_t rows PARAMETER(parameter_unit_one, 1, 64, "Areas down") USUAL(4, 16);
} imaging_tone_equalization;

typedef struct imaging_haze {
    packed_float3 air MEANING("Light of the air, where none is measured");
    float strength PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Share of the haze removed, where negative values add haze") USUAL(0.0F, 1.0F);
    float minimum_transmission PARAMETER(parameter_unit_one, 0x1p-126F, 1.0F, "Least share of a surface's light that counts as seen, which holds noise back") USUAL(0.05F, 0.3F);
    float air_tolerance PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Difference from the air below which a texel is sky and keeps its light");
    float veil_power PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Exponent of the mean that finds the clearest texel, where 1 is the plain mean") USUAL(1.0F, 16.0F);
    float spread PARAMETER(parameter_unit_short_side, 0x1p-63F, __FLT_MAX__, "Share of the short side over which measured air keeps its color");
    float selectivity PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "How strongly the brightest, clearest air sets the color");
    float smoothness PARAMETER(parameter_unit_stop, 0x1p-63F, 0x1p63F, "Stops of texture at which a cell counts as a surface and not as air");
    float clipping PARAMETER(parameter_unit_one, 0x1p-126F, INFINITY, "Light at which a channel stops recording");
} imaging_haze;

typedef struct imaging_local_tone {
    imaging_light_weights light;
    float pivot PARAMETER(parameter_unit_stop, -__FLT_MAX__, __FLT_MAX__, "Middle gray as the logarithm of light, where shadows end and highlights start") USUAL(-4.0F, 0.0F);
    packed_float2 contrast PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Contrast of areas, where 1 leaves it alone") LANES("shadows", "highlights") USUAL(0.0F, 2.0F);
    packed_float2 lift PARAMETER(parameter_unit_stop, -__FLT_MAX__, __FLT_MAX__, "Stops added") LANES("shadows", "highlights") USUAL(-4.0F, 4.0F);
    float reach PARAMETER(parameter_unit_stop, 0x1p-126F, __FLT_MAX__, "Stops from the pivot to half of the lift") USUAL(1.0F, 4.0F);
    packed_float2 detail PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Share of the gain on detail the ends of the scale take") LANES("shadows", "highlights") USUAL(0.0F, 1.0F);
    float edge PARAMETER(parameter_unit_stop, 0x1p-23F, __FLT_MAX__, "Stops of contrast above which a change of light is an edge and stays") USUAL(0.25F, 2.0F);
    float noise PARAMETER(parameter_unit_stop, 0.0F, __FLT_MAX__, "Contrast of grain at the pivot in stops, which gets no gain") USUAL(0.0F, 0.1F);
    float darkest MEANING("Stops from the pivot to the darkest light told apart. What is darker is treated as this");
    float brightest MEANING("Stops from the pivot to the brightest light told apart");
    imaging_tone_equalization equalization;
    imaging_haze haze;

#ifdef __METAL_VERSION__
    auto extremity(const float level) const -> float { return level * level / (level * level + reach * reach); }
#endif
} imaging_local_tone;

typedef struct imaging_local_tone_pass {
    imaging_local_tone tone;
    uint32_t references MEANING("Lights from the darkest to the brightest that each level is averaged around, at most the contrast of an edge apart");
    uint32_t levels MEANING("Levels read for their averages, each half the size of the one before");
    uint32_t base MEANING("Level that decides which area a texel belongs to for the tone curve, 0 for each texel alone");
    uint32_t veil MEANING("Level whose texels of like light share one haze, 0 to take a given veil as it is");
    shading_kernel_origin origin MEANING("Pixel of the whole picture at the first pixel of this one");
    shading_kernel_origin whole MEANING("Pixels of the whole picture, over which areas and the light of the air lie");
} imaging_local_tone_pass;

typedef struct imaging_depth_veil {
    float density PARAMETER(parameter_unit_per_meter, 0.0F, __FLT_MAX__, "Extinction for each unit of distance") USUAL(0.0F, 0.1F);
} imaging_depth_veil;

typedef struct imaging_nearby_tone {
    imaging_local_tone tone;
    float radius PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "Reach of the surround in the units of the place") USUAL(4.0F, 128.0F);
    float gain PARAMETER(parameter_unit_one, -1.0F, __FLT_MAX__, "Gain on detail smaller than the surround, where 0 leaves it alone and -1 removes it") USUAL(-1.0F, 2.0F);
} imaging_nearby_tone;

static_assert(sizeof(imaging_tone_equalization) == 24U && alignof(imaging_tone_equalization) == 4U);
static_assert(sizeof(imaging_haze) == 44U && alignof(imaging_haze) == 4U);
static_assert(sizeof(imaging_local_tone) == 128U && alignof(imaging_local_tone) == 4U);
static_assert(sizeof(imaging_local_tone_pass) == 160U && alignof(imaging_local_tone_pass) == 4U);
static_assert(sizeof(imaging_depth_veil) == 4U && alignof(imaging_depth_veil) == 4U);
static_assert(sizeof(imaging_nearby_tone) == 136U && alignof(imaging_nearby_tone) == 4U);

#ifndef __METAL_VERSION__

typedef enum __attribute__((enum_extensibility(closed))) imaging_local_tone_role : uint32_t {
    imaging_local_tone_role_scene MEANING("Linear light, premultiplied by its coverage"),
    imaging_local_tone_role_veil MEANING("Share of the light that comes from the air, in red, where the picture alone does not have to tell"),
    imaging_local_tone_role_depth MEANING("Distance of each pixel in red, which the density turns into a veil"),
    imaging_local_tone_role_air MEANING("Light of the air over the picture. Taken from one frame and given to the rest of a shot, it keeps the haze from pulsing"),
    imaging_local_tone_role_curves MEANING("Equalizing curve of each area, one a row. Given to the rest of a shot, they keep the contrast from pulsing"),
    imaging_local_tone_role_picture MEANING("The finished picture, premultiplied")
} imaging_local_tone_role;

typedef struct imaging_detail_gain {
    float width PARAMETER(parameter_unit_short_side, 0x1p-126F, 1.0F, "Width of the detail as a share of the short side of the picture") USUAL(0.001F, 0.2F);
    float gain PARAMETER(parameter_unit_one, -1.0F, __FLT_MAX__, "Gain on detail of that width, where 0 leaves it alone and -1 removes it") USUAL(-1.0F, 2.0F);
} imaging_detail_gain;

typedef struct imaging_tone_by_area {
    imaging_local_tone tone;
    const imaging_detail_gain* _Nullable COUNTED_BY(gain_count) gains MEANING("Narrowest first. A width between two takes a gain between theirs, and one past the ends the gain of the nearest");
    size_t gain_count;
    float area PARAMETER(parameter_unit_short_side, 0.0F, 1.0F, "Width of the area that shares one tone, 0 for each pixel alone") USUAL(0.0F, 0.2F);
    float veil PARAMETER(parameter_unit_short_side, 0.0F, 1.0F, "Width over which like light shares one haze, 0 to take a given veil as it is") USUAL(0.0F, 0.1F);
    float density PARAMETER(parameter_unit_per_meter, 0.0F, __FLT_MAX__, "Extinction for each unit of distance, where distances are given") USUAL(0.0F, 0.1F);
    uint32_t measures_air MEANING("1 finds the light of the air in the picture, 0 takes the one stated");
    shading_kernel_origin origin SUPPLIED("Pixel of the whole picture at the first pixel of this one");
    shading_kernel_origin whole SUPPLIED(
        "Pixels of the whole picture where this one is a part of it, 0 where it is all of it. Widths are shares of the whole. A part takes the curves of the whole, and its air "
        "where that is measured, which the plan finds in a copy of the whole at any size");
} imaging_tone_by_area;

static_assert(sizeof(imaging_detail_gain) == 8U && alignof(imaging_detail_gain) == 4U);
static_assert(sizeof(imaging_tone_by_area) == 176U && alignof(imaging_tone_by_area) == 8U);

#endif

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] RECORD(imaging_local_tone_role) size_t imaging_local_tone_plan(const imaging_tone_by_area* _Nonnull tone, SCHEDULING_OUTPUT);

#ifdef __cplusplus
}
#endif

#else

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LEVELS]

[[gnu::always_inline]] static inline auto level_of(const float4 color, const imaging_local_tone tone) -> float {
    return metal::clamp(tone.light.stops(color) - tone.pivot, tone.darkest, tone.brightest);
}

template <typename T>
static inline auto pulled(const T offset, const float edge) -> T {
    const T squared = offset * offset / (edge * edge);
    return offset * metal::exp(-0.5F * squared * squared);
}

// --- [TONE]

[[gnu::always_inline]] static inline auto tone_change(const float base, const imaging_local_tone tone) -> float {
    const bool dark = base < 0.0F;
    return ((dark ? tone.contrast.x : tone.contrast.y) - 1.0F) * base + (dark ? tone.lift.x : tone.lift.y) * tone.extremity(base);
}

[[gnu::always_inline]] static inline auto kept_detail(const float band, const float level, const uint octave, const imaging_local_tone tone) -> float {
    const float squared = band * band;
    const float grain = tone.noise * tone.noise * metal::exp2(-level - 2.0F * float(octave));
    return band * squared / (squared + grain + FLT_MIN) * metal::mix(1.0F, level < 0.0F ? tone.detail.x : tone.detail.y, tone.extremity(level));
}

template <typename Tap>
[[gnu::always_inline]] static inline auto viewed(const float4 color, const imaging_nearby_tone record, const Tap tap) -> float4 {
    const imaging_local_tone tone = record.tone;
    const float level = level_of(color, tone);
    constexpr uint taps = 16U;
    const float2 sum = fold(Steps<taps>(), float2(0.0F, 1.0F), [&](const uint index, const float2 held) __attribute__((always_inline)) {
        const float4 seen = tap(record.radius * fibonacci_point(index, taps).disc());
        return held + metal::saturate(seen.a) * float2(pulled(level_of(seen, tone) - level, tone.edge), 1.0F);
    });
    const float base = sum.x / sum.y;
    return float4(color.rgb * metal::exp2(tone_change(level + base, tone) + record.gain * kept_detail(-base, level, 0U, tone)), color.a);
}

#endif
