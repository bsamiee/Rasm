#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/imaging/color/luts.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/perceptual.h"
#include "graphics/shading/color/spaces.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) Selection_limit : uint32_t { selection_limit_terms = 32U } Selection_limit;

typedef enum __attribute__((enum_extensibility(closed))) Selection_measure : uint32_t {
    selection_measure_light MEANING("Luminance in stops"),
    selection_measure_mean_light MEANING("Root mean square of the channels in stops"),
    selection_measure_peak_light MEANING("Brightest channel in stops"),
    selection_measure_level MEANING("Luminance as stored"),
    selection_measure_covering_level MEANING("Luminance times coverage"),
    selection_measure_channels MEANING("Every channel at once, the least against the low bound and the greatest against the high one"),
    selection_measure_hue MEANING("Place on the hexagon of red, green and blue in turns, 0 at magenta and 1/6 at red"),
    selection_measure_saturation MEANING("Distance of the least channel below the greatest, as a share of the greatest"),
    selection_measure_colorfulness MEANING("Distance of the three channels from luminance, summed"),
    selection_measure_relative_colorfulness MEANING("That distance against the light it lies in"),
    selection_measure_perceived_hue MEANING("Oklab hue in turns, which stays itself as chroma rises"),
    selection_measure_perceived_chroma MEANING("Oklab chroma"),
    selection_measure_perceived_lightness MEANING("Oklab lightness"),
    selection_measure_coverage MEANING("Alpha"),
    selection_measure_value MEANING("Red channel as stored, as a matte, a distance or a drawn stroke holds it"),
    selection_measure_distance MEANING("Red channel as a distance, which the background does not have"),
    selection_measure_height MEANING("Place of a stored position along the axis"),
    selection_measure_facing MEANING("Cosine between a stored normal and the axis")
} Selection_measure;

typedef enum __attribute__((enum_extensibility(closed))) Selection_answer : uint32_t {
    selection_answer_window MEANING("Whole between the bounds, with an edge of twice the softness centered on each"),
    selection_answer_outside MEANING("Whole beyond the bounds, with the same edges"),
    selection_answer_value MEANING("The measured value itself, held between 0 and 1")
} Selection_answer;

typedef enum __attribute__((enum_extensibility(closed))) Selection_join : uint32_t {
    selection_join_start MEANING("The term alone"),
    selection_join_add MEANING("The greater of the two"),
    selection_join_least MEANING("The lesser of the two"),
    selection_join_subtract MEANING("The difference, held above 0"),
    selection_join_intersect MEANING("The product, as for edges that have nothing to do with each other"),
    selection_join_exclude MEANING("The share the term leaves of what was held"),
    selection_join_unite MEANING("The share that either covers, as for unrelated edges")
} Selection_join;

typedef enum __attribute__((enum_extensibility(closed))) Selection_place : uint32_t { selection_place_canvas, selection_place_layer } Selection_place;

typedef struct Selection_key {
#ifdef __METAL_VERSION__
    metal::texture2d<float, metal::access::sample> picture;
#else
    metal_table_texture picture MEANING("Picture measured at the same place, of any size. None measures the picture the selection is made on");
#endif
    Selection_measure measure;
    Selection_answer answer;
    float low MEANING("Least value inside, in the unit of the measure. Negative infinity leaves it open");
    float high MEANING("Greatest value inside. A hue may run past 1 or start below 0");
    float softness MEANING("Half the width of each edge, in the unit of the measure");
    packed_float3 axis MEANING("Share of each channel in luminance, or the direction a height or a normal is measured along");
#ifdef __METAL_VERSION__
    auto measured(const float4 stored) const -> float2;
    auto answered(const float2 value) const -> float;
    auto operator()(const float4 stored) const -> float;
#endif
} Selection_key;

typedef struct Selection_term {
    Selection_key key;
    Selection_join join;
    uint32_t from MEANING("Earlier term whose result this one joins, counted from 1. 0 joins the one before it");
    uint32_t earlier MEANING("Earlier term whose result the window reads in place of a measure, counted from 1. 0 measures the key");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the term that counts");
    uint32_t inverted;
    Selection_place place MEANING("Whether a layer's term is read over the canvas or over the layer. With no picture, that is the backdrop or the layer itself");
} Selection_term;

typedef struct Selection {
    uint32_t terms MEANING("Terms that follow as records, 0 to select everything");
    uint32_t reserved[3];
} Selection;

static_assert(sizeof(Selection_limit) == 4U && sizeof(Selection_measure) == 4U && sizeof(Selection_answer) == 4U && sizeof(Selection_join) == 4U && sizeof(Selection_place) == 4U);
static_assert(sizeof(Selection_key) == 40U && alignof(Selection_key) == 8U);
static_assert(sizeof(Selection_term) == 64U && alignof(Selection_term) == 8U);
static_assert(sizeof(Selection) == sizeof(metal_step_header) && alignof(Selection) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

// --- [MEASURES]

inline auto hexcone_hue(const float3 rgb) -> float {
    const uint3 order = channel_order(rgb);
    const uint peak = order.x;
    const float low = rgb[order.z], high = rgb[peak];
    const float3 value = channel_fraction(rgb, float3(low), float3(high));
    return high > low ? metal::fract((1.0F + 2.0F * float(peak) + (value.gbr - value.brg)[peak]) / 6.0F) : 0.0F;
}

static inline auto colorfulness(const float3 chroma) -> float {
    const float3 magnitude = metal::abs(chroma);
    return magnitude.r + magnitude.g + magnitude.b;
}

struct Relative_colorfulness {
    static constexpr constant float knee = 0.15F;
    static constexpr constant float low_gain = 5.0F;
    static constexpr constant float chroma_floor = 0.07F;
    static constexpr constant float least_divisor = 1e-6F;

    static auto brightness(const float luma) -> float { return metal::saturate((luma - 0.001F) / 0.009F); }

    static auto of(const float3 rgb, const float luma) -> float {
        const float distance = colorfulness(rgb - luma);
        const float bright = distance / metal::max(least_divisor + chroma_floor * distance, knee + rgb.r + rgb.g + rgb.b);
        return metal::mix(distance * low_gain, bright, brightness(luma));
    }
};

template <typename T>
static inline auto light_stops(const T light) -> T {
    return metal::log2(metal::max(light, 1e-6F));
}

inline auto Selection_key::measured(const float4 stored) const -> float2 {
    constexpr float least_chroma = 1e-4F;
    const float3 weights(axis);
    const float3 rgb = unpremultiply_translucent(stored).rgb;
    const float luma = metal::dot(rgb, weights);
    const float2 range = channel_range(rgb);
    const auto perceived = [&] { return rgb_to_oklab(rgb); };
    const auto turned = [&](const float2 plane) { return present(metal::precise::atan2(plane.y, plane.x) / math_tau, metal::length(plane) > least_chroma); };
    switch (measure) {
    case selection_measure_light:
        return light_stops(luma);
    case selection_measure_mean_light:
        return light_stops(metal::length(metal::max(rgb, 0.0F)) * metal::rsqrt(3.0F));
    case selection_measure_peak_light:
        return light_stops(range.y);
    case selection_measure_level:
        return luma;
    case selection_measure_covering_level:
        return metal::dot(stored.rgb, weights);
    case selection_measure_channels:
        return range;
    case selection_measure_hue:
        return present(hexcone_hue(rgb), range.y > range.x);
    case selection_measure_saturation:
        return range.y > 0.0F ? 1.0F - metal::max(range.x, 0.0F) / range.y : 0.0F;
    case selection_measure_colorfulness:
        return colorfulness(rgb - luma);
    case selection_measure_relative_colorfulness:
        return Relative_colorfulness::of(rgb, luma);
    case selection_measure_perceived_hue:
        return turned(perceived().yz);
    case selection_measure_perceived_chroma:
        return metal::length(perceived().yz);
    case selection_measure_perceived_lightness:
        return perceived().x;
    case selection_measure_coverage:
        return stored.a;
    case selection_measure_value:
        return stored.r;
    case selection_measure_distance:
        return present(stored.r, surface_depth(stored.r));
    case selection_measure_height:
        return metal::dot(stored.rgb, weights);
    case selection_measure_facing:
        return present(metal::dot(safe_normalize(stored.rgb), weights), metal::any(stored.rgb != 0.0F));
    }
}

inline auto Selection_key::answered(const float2 value) const -> float {
    const auto risen = [&](const float past) { return softness > 0.0F ? smootherstep(-softness, softness, past) : float(past >= 0.0F); };
    const bool2 bounded = metal::isfinite(float2(low, high));
    const auto window = [&] {
        const bool turned = (measure == selection_measure_hue || measure == selection_measure_perceived_hue) && metal::all(bounded);
        const float radius = 0.5F * metal::fract(high - low);
        const float offset = value.x - metal::fract(low) - radius;
        const float2 inside = turned ? float2(radius - metal::abs(offset - metal::rint(offset)), INFINITY) : metal::select(float2(INFINITY), float2(value.x - low, high - value.y), bounded);
        const bool open = turned ? high - low >= 1.0F : !metal::any(bounded);
        return open ? 1.0F : risen(inside.x) * risen(inside.y);
    };
    const auto level = [&]() -> float {
        switch (answer) {
        case selection_answer_window:
            return window();
        case selection_answer_outside:
            return 1.0F - window();
        case selection_answer_value:
            return metal::saturate(value.x);
        }
    };
    return metal::any(metal::isnan(value)) ? 0.0F : level();
}

inline auto Selection_key::operator()(const float4 stored) const -> float {
    const bool reads_color = measure < selection_measure_coverage;
    return !reads_color || (stored.a > 0.0F && present(stored)) ? answered(measured(stored)) : 0.0F;
}

// --- [TERMS]

static inline auto selection_joined(const Selection_join join, const float held, const float own) -> float {
    switch (join) {
    case selection_join_start:
        return own;
    case selection_join_add:
        return metal::max(held, own);
    case selection_join_least:
        return metal::min(held, own);
    case selection_join_subtract:
        return metal::max(held - own, 0.0F);
    case selection_join_intersect:
        return held * own;
    case selection_join_exclude:
        return held * (1.0F - own);
    case selection_join_unite:
        return own + held * (1.0F - own);
    }
}

template <typename Read>
static inline auto selected(const device uchar* const first, const uint count, const Read read) -> float {
    metal::array<float, selection_limit_terms> results;
    const Steps<selection_limit_terms> terms(count);
    fold(terms, first, [&](const uint at, const device uchar* const record) {
        const Selection_term term = parameters_of<Selection_term>(record);
        const auto result = [&](const uint named) { return results[metal::min(named, at) - 1U]; };
        const float level = term.earlier == 0U ? term.key(read(term)) : at > 0U ? term.key.answered(result(term.earlier)) : 0.0F;
        const float own = term.share * (term.inverted != 0U ? 1.0F - level : level);
        const bool rising = term.join == selection_join_add || term.join == selection_join_unite;
        const float held = at == 0U ? float(!rising) : result(term.from == 0U ? at : term.from);
        results[at] = selection_joined(term.join, held, own);
        return next_record(record);
    });
    return terms.count > 0U ? results[terms.count - 1U] : 1.0F;
}
#endif
