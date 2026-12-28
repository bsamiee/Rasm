#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "transfers.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/iteration.h"
#include "luts.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) Tone_curve_white : uint32_t { tone_curve_white_none, tone_curve_white_scaled, tone_curve_white_bent } Tone_curve_white;

typedef struct Tone_curve_parameters {
    float preserve_hue MEANING("Share of the hue of the light a curve on each channel keeps");
    uint32_t inverted MEANING("1 to return the light a curve took, for the curves that have an inverse");
} Tone_curve_parameters;

typedef struct Tone_curve_sigmoid_parameters {
    Tone_curve_parameters tone_curve;
    float white MEANING("Brightest light shown, where 1 is paper white");
    float offset MEANING("Scene light added before the curve, as fog in the film");
    float exponent MEANING("Steepness of the film. With no skew, contrast at middle gray over the share of white left above it");
    float skew MEANING("Steepness of the paper, 1 for a curve as round in the shadows as in the highlights");
    float middle_gray MEANING("Scene light of middle gray");
    float shown_gray MEANING("Light middle gray is shown at");
} Tone_curve_sigmoid_parameters;

typedef struct Tone_curve_segmented_parameters {
    Tone_curve_parameters tone_curve;
    packed_float2 toe;
    float shoulder;
    float end;
    float top;
    float gamma;
    float white;
} Tone_curve_segmented_parameters;

typedef struct Tone_curve_logarithmic_parameters {
    metal_table_texture statistic;
    Tone_curve_parameters tone_curve;
    float white;
    float bias;
    float scale;
} Tone_curve_logarithmic_parameters;

typedef struct Tone_curve_rational_parameters {
    metal_table_texture statistic MEANING("Measured light shown as 1, in place of the stated white");
    Tone_curve_parameters tone_curve;
    float exposure MEANING("Factor on the light before the curve");
    float white MEANING("Light shown as 1");
    Tone_curve_white role MEANING("Whether white is left where the curve puts it, scales the curve, or sets its quadratic term");
    float ceiling MEANING("Brightest light shown");
    packed_float2 numerator MEANING("Quadratic and linear term above the line");
    packed_float3 denominator MEANING("Quadratic, linear and constant term below it");
    uint32_t mirrored MEANING("1 bends light below zero as it bends light above, 0 shows none of it");
} Tone_curve_rational_parameters;

typedef struct Eetf_parameters {
    float source;
    float peak;
    float black;
    float knee_offset;
    Dynamic_range_parameters signal;
} Eetf_parameters;

typedef struct Photoreceptor_parameters {
    float intensity;
    uint32_t has_contrast;
    float contrast;
    float light;
    float chromatic;
    packed_float3 luminance;
    metal_table_texture log_mean;
    metal_table_texture log_maximum;
    metal_table_texture log_minimum;
    metal_table_texture mean_color;
} Photoreceptor_parameters;

static_assert(sizeof(Tone_curve_white) == 4U && alignof(Tone_curve_white) == 4U);
static_assert(sizeof(Tone_curve_parameters) == 8U && alignof(Tone_curve_parameters) == 4U);
static_assert(sizeof(Tone_curve_sigmoid_parameters) == 32U && alignof(Tone_curve_sigmoid_parameters) == 4U);
static_assert(sizeof(Tone_curve_segmented_parameters) == 36U && alignof(Tone_curve_segmented_parameters) == 4U);
static_assert(sizeof(Tone_curve_logarithmic_parameters) == 32U && alignof(Tone_curve_logarithmic_parameters) == 8U);
static_assert(sizeof(Tone_curve_rational_parameters) == 56U && alignof(Tone_curve_rational_parameters) == 8U);
static_assert(sizeof(Eetf_parameters) == 24U && alignof(Eetf_parameters) == 4U);
static_assert(sizeof(Photoreceptor_parameters) == 64U && alignof(Photoreceptor_parameters) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline Tone_curve_rational_parameters tone_curve_reinhard(const Tone_curve_parameters tone_curve, const float white) {
    const Tone_curve_rational_parameters curve = {
        .statistic = {},
        .tone_curve = tone_curve,
        .exposure = 1.0F,
        .white = white,
        .role = tone_curve_white_bent,
        .ceiling = __FLT_MAX__,
        .numerator = {0.0F, 1.0F},
        .denominator = {0.0F, 1.0F, 1.0F},
        .mirrored = 1U,
    };
    return curve;
}

static inline Tone_curve_rational_parameters tone_curve_hable(
    const Tone_curve_parameters tone_curve, const float a, const float b, const float c, const float d, const float e, const float f, const float white) {
    const Tone_curve_rational_parameters curve = {
        .statistic = {},
        .tone_curve = tone_curve,
        .exposure = 1.0F,
        .white = white,
        .role = tone_curve_white_scaled,
        .ceiling = __FLT_MAX__,
        .numerator = {a * (1.0F - e / f), b * (c - e / f)},
        .denominator = {a, b, d * f},
        .mirrored = 0U,
    };
    return curve;
}

static inline Tone_curve_rational_parameters tone_curve_aces_fitted(const Tone_curve_parameters tone_curve) {
    const Tone_curve_rational_parameters curve = {
        .statistic = {},
        .tone_curve = tone_curve,
        .exposure = 0.6F,
        .white = 1.0F,
        .role = tone_curve_white_none,
        .ceiling = 1.0F,
        .numerator = {2.51F, 0.03F},
        .denominator = {2.43F, 0.59F, 0.14F},
        .mirrored = 0U,
    };
    return curve;
}

#ifdef __METAL_VERSION__
inline auto preserve_hue(const float3 input, const float3 mapped, const float preserve) -> float3 {
    const uint3 order = channel_order(input).zyx;
    const float3 ordered = float3(input[order.x], input[order.y], input[order.z]);
    const float3 ranked = float3(mapped[order.x], mapped[order.y], mapped[order.z]);
    const float midscale = channel_fraction(ordered.y, ordered.x, ordered.z);
    const float naive = (1.0F - preserve) * ranked.y + preserve * (ranked.x + (ranked.z - ranked.x) * midscale);
    const float ratio = ordered.x > 0.0F ? ordered.x / ordered.y : 0.0F;
    const float blend = 2.0F * ratio / (1.0F + ratio);
    const float target = blend * (mapped.x + mapped.y + mapped.z) + (1.0F - blend) * (ranked.x + naive + ranked.z);
    const bool lowered = naive <= ranked.y;
    const float anchor = metal::select(ranked.x, ranked.z, lowered);
    const float2 share = metal::select(float2(1.0F - midscale, midscale), float2(midscale, 1.0F - midscale), bool2(lowered));
    const float corrected = ((1.0F - preserve) * ranked.y + preserve * (share.x * anchor + share.y * (target - anchor))) / (1.0F + preserve * share.y);
    const float3 raised = float3(anchor, corrected, target - anchor - corrected);
    const float3 placed = metal::select(raised, raised.zyx, bool3(lowered));
    const uint3 channels = uint3(0U, 1U, 2U);
    return metal::select(metal::select(float3(placed.z), float3(placed.y), channels == order.y), float3(placed.x), channels == order.x);
}

inline auto tone_curve_graded(const float3 input, const float3 mapped, const Tone_curve_parameters parameters) -> float3 {
    return parameters.preserve_hue == 0.0F ? mapped : preserve_hue(input, mapped, parameters.preserve_hue);
}

inline auto tone_curve_of(const Tone_curve_parameters parameters) -> Tone_curve_parameters { return parameters; }

template <typename Parameters>
inline auto tone_curve_of(const Parameters parameters) -> Tone_curve_parameters {
    return parameters.tone_curve;
}

template <auto& Shown, auto& Restored, typename Parameters>
[[gnu::always_inline]] inline auto tone_curve_applied(const float3 color, const Parameters parameters) -> float3 {
    const Tone_curve_parameters curve = tone_curve_of(parameters);
    return curve.inverted != 0U ? Restored(color, parameters) : tone_curve_graded(color, Shown(color, parameters), curve);
}

inline auto observed_statistic(const metal_table_texture statistic) -> float4 {
    const float4 sample = metal::is_null_texture(statistic) ? float4(0.0F) : statistic.read(uint2(0U));
    return sample.a > 0.0F && present(sample) ? sample : float4(0.0F);
}

inline auto white_level(const metal_table_texture statistic, const float value) -> float {
    const float measured = observed_statistic(statistic).r;
    const float white = measured > 0.0F ? measured : value;
    return white > 0.0F ? white : 1.0F;
}

struct Segmented_curve {
    float2 toe;
    float shoulder;
    float end;
    float gamma;
    float ceiling;
    float2 scale;
    float2 power;

    static auto of(const Tone_curve_segmented_parameters curve) -> Segmented_curve {
        const float2 toe(curve.toe);
        const float knee = toe.y + curve.shoulder - toe.x;
        const float ceiling = metal::fast::powr(curve.top, curve.gamma);
        const float bent = metal::fast::powr(knee, curve.gamma);
        const float2 slope = curve.gamma * float2(toe.x, curve.end - curve.shoulder) * float2(1.0F, metal::fast::powr(knee, curve.gamma - 1.0F));
        return {toe, curve.shoulder, curve.end, curve.gamma, ceiling, float2(metal::fast::powr(toe.y, curve.gamma), bent - ceiling), safe_div(slope, float2(toe.y, ceiling - bent), float2(1.0F))};
    }

    auto operator()(const float3 light) const -> float3 {
        const float3 straight = metal::powr(metal::max(toe.y + light - toe.x, 0.0F), gamma);
        const float3 low = scale.x * metal::powr(safe_div(light, float3(toe.x)), power.x);
        const float3 high = ceiling + scale.y * metal::powr(metal::saturate(safe_div(end - light, float3(end - shoulder))), power.y);
        return metal::select(metal::select(high, straight, light < shoulder), low, light < toe.x);
    }

    auto restored(const float3 shown) const -> float3 {
        const float3 straight = toe.x + metal::powr(shown, 1.0F / gamma) - toe.y;
        const float3 low = toe.x * metal::powr(safe_div(shown, float3(scale.x)), 1.0F / power.x);
        const float3 high = end - (end - shoulder) * metal::powr(metal::saturate(safe_div(shown - ceiling, float3(scale.y))), 1.0F / power.y);
        return metal::select(metal::select(high, straight, shown < ceiling + scale.y), low, shown < scale.x);
    }
};

struct Rational_curve {
    float2 numerator;
    float3 denominator;
    float scale;

    static auto of(const Tone_curve_rational_parameters curve) -> Rational_curve {
        const float2 numerator(curve.numerator);
        const float3 denominator(curve.denominator);
        const float white = curve.role == tone_curve_white_none ? 1.0F : curve.exposure * white_level(curve.statistic, curve.white);
        const float bend = denominator.x + (denominator.y - numerator.y) / white + denominator.z / (white * white);
        const Rational_curve stated{float2(curve.role == tone_curve_white_bent ? bend : numerator.x, numerator.y), denominator, 1.0F};
        const float shown = curve.role == tone_curve_white_scaled ? stated(float3(white)).x : 1.0F;
        return {stated.numerator, denominator, shown != 0.0F ? 1.0F / shown : 1.0F};
    }

    auto operator()(const float3 light) const -> float3 {
        const float3 beyond = 1.0F / metal::max(light, 1.0F);
        const float3 level = metal::min(light, 1.0F);
        return scale * safe_div(level * (numerator.x * level + numerator.y * beyond), level * (denominator.x * level + denominator.y * beyond) + denominator.z * beyond * beyond);
    }

    auto restored(const float3 shown) const -> float3 {
        const float3 level = shown / scale;
        const float3 a = numerator.x - denominator.x * level;
        const float3 b = numerator.y - denominator.y * level;
        const float3 c = denominator.z * level;
        const float3 root = metal::sqrt(metal::max(b * b + 4.0F * a * c, 0.0F));
        return metal::max(metal::select((root - b) / (2.0F * metal::max(a, FLT_EPSILON)), 2.0F * c / metal::max(root + b, FLT_EPSILON), b >= 0.0F || a <= 0.0F), 0.0F);
    }
};

inline auto tone_curve_sigmoid_shown(const float3 color, const Tone_curve_sigmoid_parameters parameters) -> float3 {
    const float ceiling = metal::fast::log(parameters.shown_gray / parameters.white) / parameters.skew;
    const float3 film =
        parameters.exponent > 0.0F ? parameters.exponent * (metal::log(parameters.offset + metal::max(color, 0.0F)) - metal::log(parameters.offset + parameters.middle_gray)) : float3(0.0F);
    const float3 paper = metal::fast::log(1.0F - metal::fast::exp(ceiling)) - film;
    return metal::min(
        parameters.white, parameters.shown_gray * metal::fast::exp(-parameters.skew * (metal::max(ceiling, paper) + metal::fast::log(1.0F + metal::fast::exp(-metal::abs(ceiling - paper))))));
}

inline auto tone_curve_segmented_shown(const float3 color, const Tone_curve_segmented_parameters parameters) -> float3 {
    const Segmented_curve curve = Segmented_curve::of(parameters);
    const float white = curve(float3(parameters.white)).x;
    return curve(metal::max(color, 0.0F)) / (white > 0.0F ? white : 1.0F);
}

template <typename T>
inline auto log_above_one(const T x) -> T {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const T shifted = 1.0F + x;
    return metal::select(metal::precise::log(shifted) * (x / (shifted - 1.0F)), x, shifted == 1.0F);
}

inline auto logarithmic_divisor(const float3 light, const float white, const Tone_curve_logarithmic_parameters parameters) -> float3 {
    const float power = -metal::log2(parameters.bias);
    const float3 argument = 2.0F * M_LN2_F + (power > 0.0F ? power * (metal::log(light) - metal::log(white)) : float3(0.0F));
    return log_above_one(white) / (parameters.scale * M_LN10_F) * (M_LN2_F + metal::max(argument, 0.0F) + log_above_one(metal::exp(-metal::abs(argument))));
}

inline auto tone_curve_logarithmic_shown(const float3 color, const Tone_curve_logarithmic_parameters parameters) -> float3 {
    const float3 light = metal::max(color, 0.0F);
    return log_above_one(light) / logarithmic_divisor(light, white_level(parameters.statistic, parameters.white), parameters);
}

inline auto tone_curve_rational_shown(const float3 color, const Tone_curve_rational_parameters parameters) -> float3 {
    const bool mirrored = parameters.mirrored != 0U;
    const float3 light = parameters.exposure * (mirrored ? metal::abs(color) : metal::max(color, 0.0F));
    const float3 shown = metal::min(Rational_curve::of(parameters)(light), parameters.ceiling);
    return mirrored ? metal::copysign(shown, color) : shown;
}

// --- [INVERSES]

inline auto tone_curve_rational_restored(const float3 color, const Tone_curve_rational_parameters parameters) -> float3 {
    const bool mirrored = parameters.mirrored != 0U;
    const float3 shown = metal::min(mirrored ? metal::abs(color) : metal::max(color, 0.0F), parameters.ceiling);
    const float3 light = Rational_curve::of(parameters).restored(shown) / parameters.exposure;
    return mirrored ? metal::copysign(light, color) : light;
}

inline auto tone_curve_segmented_restored(const float3 color, const Tone_curve_segmented_parameters parameters) -> float3 {
    const Segmented_curve curve = Segmented_curve::of(parameters);
    const float white = curve(float3(parameters.white)).x;
    return curve.restored(metal::max(color, 0.0F) * (white > 0.0F ? white : 1.0F));
}

inline auto tone_curve_logarithmic_restored(const float3 color, const Tone_curve_logarithmic_parameters parameters) -> float3 {
    constexpr uint halvings = 24U;
    constexpr float2 stops(-24.0F, 24.0F);
    const float white = white_level(parameters.statistic, parameters.white);
    const float3 shown = metal::max(color, 0.0F);
    const metal::float2x3 bounds = fold(Steps<halvings>(), metal::float2x3(float3(stops.x), float3(stops.y)), [&](const uint, const metal::float2x3 held) {
        const float3 middle = 0.5F * (held[0] + held[1]);
        const float3 light = white * metal::exp2(middle);
        const bool3 darker = log_above_one(light) < shown * logarithmic_divisor(light, white, parameters);
        return metal::float2x3(metal::select(held[0], middle, darker), metal::select(middle, held[1], darker));
    });
    return metal::select(float3(0.0F), white * metal::exp2(0.5F * (bounds[0] + bounds[1])), shown > 0.0F);
}

inline auto tone_curve_sigmoid_restored(const float3 color, const Tone_curve_sigmoid_parameters parameters) -> float3 {
    const float floor = metal::powr(parameters.shown_gray / parameters.white, 1.0F / parameters.skew);
    const float3 paper = metal::max(metal::powr(parameters.shown_gray / metal::clamp(color, FLT_MIN, parameters.white), 1.0F / parameters.skew) - floor, FLT_EPSILON);
    return metal::max((parameters.offset + parameters.middle_gray) * metal::powr((1.0F - floor) / paper, 1.0F / parameters.exponent) - parameters.offset, 0.0F);
}

inline auto pbr_neutral_restored(const float3 color, const Tone_curve_parameters) -> float3 {
    constexpr float fresnel = 0.04F;
    constexpr float specular = 0.8F - fresnel;
    constexpr float desaturation = 0.15F;
    const float3 shown = metal::max(color, 0.0F);
    const float peak = metal::max3(shown.r, shown.g, shown.b);
    const auto expanded = [&] {
        const float before = (1.0F - specular) * (1.0F - specular) / metal::max(1.0F - peak, FLT_EPSILON) - (1.0F - specular) + specular;
        const float gain = desaturation * (before - peak) + 1.0F;
        return (peak + (shown - peak) * gain) * (before / peak);
    };
    const float3 shifted = peak < specular ? shown : expanded();
    const float least = metal::max(metal::min3(shifted.r, shifted.g, shifted.b), 0.0F);
    return shifted + (least < fresnel ? 2.0F * metal::sqrt(fresnel * least) - least : fresnel);
}

// --- [DISPLAY]

inline auto eetf_applied(const float3 color, const Eetf_parameters parameters) -> float3 {
    const float fitted = metal::min(parameters.peak, parameters.source);
    const float black = metal::powr(st2084_c1, st2084_m2);
    const float3 levels = pq_encoded(float3(parameters.source, fitted, parameters.black * fitted) / st2084_peak) - black;
    const float ceiling = levels.x;
    const float peak = metal::saturate(safe_div(levels.y, ceiling));
    const float floor = metal::clamp(safe_div(levels.z, ceiling), 0.0F, peak);
    const float start = (1.0F + parameters.knee_offset) * peak - parameters.knee_offset;
    const float power = floor > 0.25F ? 1.0F / floor : 4.0F;
    const float gain = 1.0F / (1.0F + safe_div(floor, peak) * metal::powr(1.0F - peak, power));
    const float3 code = metal::saturate(safe_div(pq_encoded(color, parameters.signal) - black, float3(ceiling)));
    const float3 t = start < 1.0F ? metal::saturate((code - start) / (1.0F - start)) : float3(0.0F);
    const float3 rolled = metal::mix(float3(start), float3(peak), metal::smoothstep(0.0F, 1.0F, t)) + (1.0F - start) * t * (1.0F - t) * (1.0F - t);
    const float3 knee = metal::select(code, rolled, code > start);
    const float3 toe = metal::fast::powr(metal::max(1.0F - knee, 0.0F), power);
    const float3 adjusted = metal::clamp(gain * (knee + floor * toe - floor) + floor, floor, peak);
    return pq_decoded(metal::fma(adjusted, float3(ceiling), float3(black)), parameters.signal);
}

inline auto negative_desaturation_applied(const float3 color) -> float3 {
    const float least = metal::min3(color.r, color.g, color.b);
    const auto neutralized = [&] {
        const float average = metal::max(metal::dot(color, float3(1.0F / 3.0F)), 0.0F);
        const float gain = channel_fraction(0.0F, average, least);
        return metal::max(gain * color - gain * least, 0.0F);
    };
    return least < 0.0F ? neutralized() : color;
}

inline auto pbr_neutral_shown(const float3 color, const Tone_curve_parameters) -> float3 {
    constexpr float fresnel = 0.04F;
    constexpr float specular = 0.8F - fresnel;
    constexpr float desaturation = 0.15F;
    const float3 bounded = metal::max(color, 0.0F);
    const float least = metal::min3(bounded.r, bounded.g, bounded.b);
    const float3 shifted = bounded - (least < 2.0F * fresnel ? least - least * least / (4.0F * fresnel) : fresnel);
    const float peak = metal::max3(shifted.r, shifted.g, shifted.b);
    const float compressed = 1.0F - (1.0F - specular) * (1.0F - specular) / (peak + (1.0F - specular) - specular);
    return peak < specular ? shifted : metal::mix(shifted * (compressed / peak), float3(compressed), 1.0F - 1.0F / (desaturation * (peak - compressed) + 1.0F));
}

inline auto photoreceptor_applied(const float3 color, const Photoreceptor_parameters parameters) -> float3 {
    const auto measured = [&] {
        const float4 high = observed_statistic(parameters.log_maximum);
        const float4 low = observed_statistic(parameters.log_minimum);
        const float4 mean = observed_statistic(parameters.log_mean);
        return high.a > 0.0F && low.a > 0.0F && mean.a > 0.0F && high.x > low.x ? metal::fma(0.7F, metal::powr(metal::saturate((high.x - mean.x) / (high.x - low.x)), 1.4F), 0.3F) : 1.0F;
    };
    const float3 weights = float3(parameters.luminance);
    const float power = parameters.has_contrast != 0U ? parameters.contrast : measured();
    const float4 mean = parameters.light == 1.0F ? float4(0.0F) : observed_statistic(parameters.mean_color);
    const float3 light = mean.a > 0.0F ? metal::fma(float3(parameters.light), color, (1.0F - parameters.light) * mean.rgb) : color;
    const float3 adapted = metal::max(metal::fma(float3(parameters.chromatic), light, (1.0F - parameters.chromatic) * metal::dot(weights, light)), 0.0F);
    const float3 magnitude = metal::abs(color);
    const float3 log_response = power == 0.0F ? float3(0.0F) : power * (metal::log(adapted) - parameters.intensity);
    const float3 difference = log_response - metal::log(magnitude);
    const float3 ratio = metal::exp(-metal::abs(difference));
    const float3 compressed = metal::select(float3(1.0F), ratio, difference > 0.0F) / (1.0F + ratio);
    return metal::copysign(metal::select(compressed, float3(0.0F), magnitude == 0.0F), color);
}
#endif
