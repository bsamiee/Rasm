#pragma once

#include "blue_noise.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifndef __METAL_VERSION__
#include <stddef.h>

#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif
#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#include "tone.h"
#include "transfers.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) Dither_tile : uint32_t {
    dither_tile_width = 48U,
    dither_tile_apron = 8U,
    dither_tile_height = 32U - dither_tile_apron,
    dither_tile_reach = dither_tile_apron + 1U,
    dither_tile_span = dither_tile_width + 2U * dither_tile_apron,
    dither_tile_rows = dither_tile_height + dither_tile_apron
} Dither_tile;

typedef enum __attribute__((enum_extensibility(closed))) Palette_limit {
    palette_limit_mixture = 8U,
    palette_limit_cluster_samples = 64U,
    palette_limit_weights = 64U,
    palette_limit_cached = 256U,
    palette_limit_entries = 1U << 16U
} Palette_limit;

typedef enum __attribute__((enum_extensibility(closed))) Code_curve_code : uint32_t { code_curve_code_power, code_curve_code_logarithmic, code_curve_code_pq, code_curve_code_hlg } Code_curve_code;

typedef enum __attribute__((enum_extensibility(closed))) Threshold_code : uint32_t {
    threshold_code_screen MEANING("A supplied screen of offsets around 0, the same for every channel"),
    threshold_code_picture MEANING("A supplied picture of thresholds from 0 to 1, one for each channel"),
    threshold_code_masks,
    threshold_code_dispersed,
    threshold_code_sequence,
    threshold_code_white
} Threshold_code;

typedef struct Code_curve {
    Code_curve_code kind;
    float exponent MEANING("Power of the curve, or stops across the range of a logarithmic one. 1 stores light itself");
    float offset MEANING("Offset of a power curve with a linear toe");

#ifdef __METAL_VERSION__
    auto mapped(const float3 value, const bool decode) const -> float3 {
        switch (kind) {
        case code_curve_code_power:
            return exponent == 1.0F ? value : power_curve_with_toe(value, float3(exponent), float3(offset), decode);
        case code_curve_code_logarithmic:
            return decode ? metal::exp2(exponent * (value - 1.0F)) : 1.0F + metal::log2(metal::max(value, FLT_MIN)) / exponent;
        case code_curve_code_pq:
            return decode ? pq_decoded(value, {st2084_peak, st2084_peak}) : pq_encoded(value);
        case code_curve_code_hlg:
            return decode ? hlg_inverse_oetf(value) : hlg_oetf(value);
        }
    }

    auto encoded(const float3 light) const -> float3 { return mapped(light, false); }

    auto operator()(const float3 code) const -> float3 { return mapped(code, true); }
#endif
} Code_curve;

typedef struct SUBJECT(pattern) Dither_parameters {
    metal_table_texture thresholds MEANING("One screen of offsets around 0, or noise masks of 4 channels stacked by frame");
    metal_table_texture weights MEANING("Share of an error each later neighbor takes, row by row");
    int32_t offset MEANING("Column of the weights that holds the pixel itself");
    uint32_t period MEANING("Frame of a noise, or draw of the place a screen starts at. 0 keeps a screen in its corner");
    uint32_t frames MEANING("Masks stacked down the thresholds");
    uint32_t doublings PARAMETER(parameter_unit_one, 0.0F, 11.0F, "Doublings of a dispersed screen from one pixel, 3 for the screen of 8 by 8");
    Threshold_code source MEANING("A supplied screen or noise mask, a dispersed screen, a sampling sequence or white noise");
    float cell PARAMETER(parameter_unit_one, 1.0F, 256.0F, "Side in pixels of the square that shares one threshold");

#ifdef __METAL_VERSION__
    template <typename Screen>
    auto threshold(const uint2 position, const Screen screen) const -> float3 {
        const uint2 at = uint2(shading::sample_position(position) / metal::max(cell, 1.0F));
        const uint2 start = metal::select(uint2(0U), pcg(uint3(period, 0U, 0U)).xy >> 16U, period != 0U);
        switch (source) {
        case threshold_code_screen:
            return float3(screen.read((at + start) % texture_extent(screen)).x);
        case threshold_code_picture:
            return float3(screen.read((at + start) % texture_extent(screen)).rgb) - 0.5F;
        case threshold_code_masks:
            return blue_noise(thresholds, metal::max(frames, 1U), at, period, 0U).xyz - 0.5F;
        case threshold_code_dispersed:
            return float3(bayer_threshold(at + start, doublings) - 0.5F);
        case threshold_code_sequence:
            return sample_sequence(at, period, 0U).triple(0U) - 0.5F;
        case threshold_code_white:
            return unit_draws(pcg(uint3(at, period))) - 0.5F;
        }
    }

    auto operator()(const uint2 position) const -> float3 { return threshold(position, thresholds); }
#endif
} Dither_parameters;

typedef struct SUBJECT(pattern) Quantized {
    float max_code PARAMETER(parameter_unit_one, 1.0F, 65535.0F, "Highest code of a channel, one below its number of levels. A palette takes its place");
    float amount PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Width of the dither in steps, where 1 keeps the mean light, or the share of an error that is passed on") USUAL(0.0F, 1.0F);
    float evenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of triangular noise, which looks equally strong at every level and shifts the mean light slightly");
    float kept_hue PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the hue that rounding of single channels may not turn");
    Code_curve curve MEANING("Curve from the picture's codes to light. Errors and distances of color are measured in light");
    uint32_t mixture PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Colors of a palette whose mean stands for one, in place of the nearest shifted by the dither. 0 and 1 take the nearest");
    Dither_parameters dither;

#ifdef __METAL_VERSION__
    auto lifted(const float3 color, const float levels, const float3 offset) const -> float3 {
        const float3 code = levels * metal::saturate(color);
        const float3 room = metal::saturate(2.0F * metal::min(code, levels - code));
        return amount * metal::mix(offset, triangular_quantile(offset + 0.5F), evenness * room);
    }

    template <typename Decode>
    auto operator()(const float3 color, const float3 offset, const Decode decode) const -> float3 {
        const float3 coded = quantized(color, max_code, lifted(color, max_code, offset), decode);
        return kept_hue > 0.0F ? preserve_hue(color, coded, kept_hue) : coded;
    }

    auto operator()(const float3 color, const float3 offset) const -> float3 { return (*this)(color, offset, curve); }
#endif
} Quantized;

typedef struct imaging_diffusion {
    Quantized rounding;
    uint32_t columns;
    uint32_t rows;
    float weights[palette_limit_weights];
} imaging_diffusion;

static_assert(sizeof(imaging_diffusion) == 336U && alignof(imaging_diffusion) == 8U);
static_assert(sizeof(Dither_tile) == 4U && alignof(Dither_tile) == 4U && sizeof(Palette_limit) == 4U && sizeof(Threshold_code) == 4U);
static_assert(sizeof(Code_curve) == 12U && alignof(Code_curve) == 4U);
static_assert(sizeof(Dither_parameters) == 40U && alignof(Dither_parameters) == 8U);
static_assert(sizeof(Quantized) == 72U && alignof(Quantized) == 8U && __builtin_offsetof(Quantized, dither) == 32U);

#ifdef __METAL_VERSION__

struct Identity_entry {
    auto operator()(const float4 entry) const -> float4 { return entry; }
};

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
typedef enum __attribute__((enum_extensibility(closed))) imaging_dither_role : uint32_t {
    imaging_dither_role_scene MEANING("Picture to round, as codes of the stated curve, premultiplied by its coverage"),
    imaging_dither_role_picture MEANING("The finished picture"),
    imaging_dither_role_palette MEANING("Colors to paint in, one a texel. Without it each channel rounds to its own levels"),
    imaging_dither_role_thresholds MEANING("Screen, picture or noise mask the thresholds come from. A mask nobody supplies is made once and kept")
} imaging_dither_role;

typedef struct SUBJECT(pattern) imaging_dither {
    Quantized rounding MEANING("Levels, strength and source of the thresholds. Its pictures are the roles");
    const float* _Nullable weights
        MEANING("Share of an error that each later neighbor takes, row by row, to pass errors on in place of thresholds. The first row starts with the pixels before this one and "
                "itself, as zeros, and rounding.dither.offset is its own column");
    size_t weight_count;
    uint32_t columns MEANING("Weights in a row");
    uint32_t mask_side PARAMETER(parameter_unit_one, 8U, 256U, "Pixels along a side of a noise mask that is made") USUAL(64U, 128U);
    imaging_noise_mask mask MEANING("How a noise mask is made");
} imaging_dither;

[[gnu::nothrow]] MEANING("Rounds a picture to few levels or the colors of a palette and hides the steps in noise, a screen or passed-on errors") size_t imaging_dither_plan(
    const imaging_dither* _Nonnull dither, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif

#ifdef __METAL_VERSION__

// --- [CHANNEL_QUANTIZATION]

template <typename Screen>
static inline auto quantized_from(const float4 color, const float2 point, const Quantized settings, const Screen screen) -> float4 {
    return float4(settings(color.rgb, settings.amount != 0.0F ? settings.dither.threshold(uint2(point), screen) : float3(0.0F)), color.a);
}

static inline auto quantized_applied(const float4 color, const float2 point, const Quantized settings) -> float4 { return quantized_from(color, point, settings, settings.dither.thresholds); }

// --- [PALETTES]

template <uint Capacity, typename Transform = Identity_entry>
[[gnu::always_inline]] inline auto cached_table(threadgroup float4 (&held)[Capacity], const metal_table_texture table, const Worker worker, const Transform transform_entry = {}) {
    each_share<Capacity>(metal::min(table_size(table), Capacity), worker, [&](const uint at) { held[at] = transform_entry(table_entry(table, at)); });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    return [table, transform_entry, cached = &held[0]](const uint at) { return at < Capacity ? cached[at] : transform_entry(table_entry(table, at)); };
}

template <uint Most = palette_limit_entries, typename Distance>
[[gnu::always_inline]] inline auto nearest_entry(const uint entries, const Distance distance) -> uint {
    return uint(fold(Steps<Most>(entries), float2(0.0F, INFINITY), [&](const uint index, const float2 held) {
        const float separation = distance(index);
        return separation < held.y ? float2(float(index), separation) : held;
    }).x);
}
#endif
