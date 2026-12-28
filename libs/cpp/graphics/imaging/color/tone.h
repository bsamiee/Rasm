#pragma once

#include "graphics/imaging/color/transfers.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/imaging/color/luts.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Tone_curve_parameters {
    float preserve_hue MEANING("Share of the hue of the light a curve on each channel keeps");
    uint32_t inverted MEANING("1 to return the light a curve took, for the curves that have an inverse");
} Tone_curve_parameters;

typedef struct Tone_curve_sigmoid_parameters {
    Tone_curve_parameters tone_curve;
    float white;
    float offset;
    float exponent;
    float skew;
    float middle_gray;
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

typedef struct Tone_curve_drago_parameters {
    metal_table_texture statistic;
    Tone_curve_parameters tone_curve;
    float white;
    float bias;
    float scale;
} Tone_curve_drago_parameters;

typedef struct Tone_curve_reinhard_extended_parameters {
    metal_table_texture statistic;
    Tone_curve_parameters tone_curve;
    float white;
} Tone_curve_reinhard_extended_parameters;

typedef struct Tone_curve_hable_parameters {
    metal_table_texture statistic;
    Tone_curve_parameters tone_curve;
    float white;
    float a;
    float b;
    float c;
    float d;
    float e;
    float f;
} Tone_curve_hable_parameters;

typedef struct Tone_curve_peak_parameters {
    Tone_curve_parameters tone_curve;
    float middle_gray MEANING("Scene light of middle gray");
    float shown_gray MEANING("Light middle gray is shown at, where 1 is paper white");
    float contrast MEANING("Stops shown for each stop of scene light at middle gray");
    float peak MEANING("Brightest light the display reaches, where 1 is paper white");
} Tone_curve_peak_parameters;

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

static_assert(sizeof(Tone_curve_parameters) == 8U && alignof(Tone_curve_parameters) == 4U);
static_assert(sizeof(Tone_curve_sigmoid_parameters) == 28U && alignof(Tone_curve_sigmoid_parameters) == 4U);
static_assert(sizeof(Tone_curve_segmented_parameters) == 36U && alignof(Tone_curve_segmented_parameters) == 4U);
static_assert(sizeof(Tone_curve_drago_parameters) == 32U && alignof(Tone_curve_drago_parameters) == 8U);
static_assert(sizeof(Tone_curve_reinhard_extended_parameters) == 24U && alignof(Tone_curve_reinhard_extended_parameters) == 8U);
static_assert(sizeof(Tone_curve_hable_parameters) == 48U && alignof(Tone_curve_hable_parameters) == 8U);
static_assert(sizeof(Tone_curve_peak_parameters) == 24U && alignof(Tone_curve_peak_parameters) == 4U);
static_assert(sizeof(Eetf_parameters) == 24U && alignof(Eetf_parameters) == 4U);
static_assert(sizeof(Photoreceptor_parameters) == 64U && alignof(Photoreceptor_parameters) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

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
    return white > 0.0F && metal::isfinite(white) ? white : 1.0F;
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

inline auto tone_curve_sigmoid_shown(const float3 color, const Tone_curve_sigmoid_parameters parameters) -> float3 {
    const float ceiling = metal::fast::log(parameters.middle_gray / parameters.white) / parameters.skew;
    const float3 film =
        parameters.exponent > 0.0F ? parameters.exponent * (metal::log(parameters.offset + metal::max(color, 0.0F)) - metal::log(parameters.offset + parameters.middle_gray)) : float3(0.0F);
    const float3 paper = metal::fast::log(1.0F - metal::fast::exp(ceiling)) - film;
    return metal::min(
        parameters.white, parameters.middle_gray * metal::fast::exp(-parameters.skew * (metal::max(ceiling, paper) + metal::fast::log(1.0F + metal::fast::exp(-metal::abs(ceiling - paper))))));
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

inline auto drago_divisor(const float3 light, const float white, const Tone_curve_drago_parameters parameters) -> float3 {
    const float power = -metal::log2(parameters.bias);
    const float3 argument = 2.0F * M_LN2_F + (power > 0.0F ? power * (metal::log(light) - metal::log(white)) : float3(0.0F));
    return log_above_one(white) / (parameters.scale * M_LN10_F) * (M_LN2_F + metal::max(argument, 0.0F) + log_above_one(metal::exp(-metal::abs(argument))));
}

inline auto tone_curve_drago_shown(const float3 color, const Tone_curve_drago_parameters parameters) -> float3 {
    const float3 light = metal::max(color, 0.0F);
    return log_above_one(light) / drago_divisor(light, white_level(parameters.statistic, parameters.white), parameters);
}

inline auto tone_curve_reinhard_shown(const float3 color, const Tone_curve_parameters) -> float3 { return color / (1.0F + metal::abs(color)); }

inline auto tone_curve_reinhard_extended_shown(const float3 color, const Tone_curve_reinhard_extended_parameters parameters) -> float3 {
    const float inverse = 1.0F / white_level(parameters.statistic, parameters.white);
    const float3 magnitude = metal::abs(color);
    const float3 compressed = color / (1.0F + magnitude);
    return metal::fma(compressed * inverse, magnitude * inverse, compressed);
}

inline auto tone_curve_hable_shown(const float3 color, const Tone_curve_hable_parameters parameters) -> float3 {
    const float lift = parameters.e / parameters.f;
    const float2 numerator(parameters.a * (1.0F - lift), parameters.b * (parameters.c - lift));
    const float shoulder = parameters.d * parameters.f;
    const auto raw = [&](const auto x) {
        const auto reciprocal = 1.0F / metal::max(x, 1.0F);
        const auto level = metal::min(x, 1.0F);
        const auto denominator = level * (parameters.a * level + parameters.b * reciprocal) + shoulder * reciprocal * reciprocal;
        return metal::select(level * (numerator.x * level + numerator.y * reciprocal) / denominator, decltype(level)(0.0F), denominator == 0.0F);
    };
    const float normalizer = raw(white_level(parameters.statistic, parameters.white));
    return raw(metal::max(color, 0.0F)) * (1.0F / (normalizer != 0.0F ? normalizer : 1.0F));
}

inline auto tone_curve_peak_shown(const float3 color, const Tone_curve_peak_parameters parameters) -> float3 {
    const float room = parameters.shown_gray / (parameters.peak - parameters.shown_gray);
    const float3 beneath = metal::powr(parameters.middle_gray / metal::max(color, 0.0F), parameters.contrast * (1.0F + room)) / room;
    return parameters.peak / (1.0F + beneath);
}

// --- [INVERSES]

inline auto tone_curve_peak_restored(const float3 color, const Tone_curve_peak_parameters parameters) -> float3 {
    const float room = parameters.shown_gray / (parameters.peak - parameters.shown_gray);
    const float3 shown = metal::clamp(color, 0.0F, parameters.peak * (1.0F - FLT_EPSILON));
    return parameters.middle_gray * metal::powr(shown / (room * (parameters.peak - shown)), 1.0F / (parameters.contrast * (1.0F + room)));
}

inline auto tone_curve_reinhard_restored(const float3 color, const Tone_curve_parameters) -> float3 { return color / metal::max(1.0F - metal::abs(color), FLT_EPSILON); }

inline auto tone_curve_reinhard_extended_restored(const float3 color, const Tone_curve_reinhard_extended_parameters parameters) -> float3 {
    const float white = white_level(parameters.statistic, parameters.white);
    const float3 shown = metal::abs(color);
    const float3 linear = 1.0F - shown;
    return metal::copysign(2.0F * shown / (linear + metal::sqrt(linear * linear + 4.0F * shown / (white * white))), color);
}

inline auto tone_curve_hable_restored(const float3 color, const Tone_curve_hable_parameters parameters) -> float3 {
    const float lift = parameters.e / parameters.f;
    const auto raw = [&](const float x) {
        return (x * (parameters.a * x + parameters.c * parameters.b) + parameters.d * parameters.e) / (x * (parameters.a * x + parameters.b) + parameters.d * parameters.f) - lift;
    };
    const float3 level = metal::max(color, 0.0F) * raw(white_level(parameters.statistic, parameters.white)) + lift;
    const float3 a = parameters.a * (1.0F - level);
    const float3 b = parameters.b * (parameters.c - level);
    const float3 c = parameters.d * (parameters.e - parameters.f * level);
    const float3 root = metal::sqrt(metal::max(b * b - 4.0F * a * c, 0.0F));
    return metal::max(metal::select((root - b) / (2.0F * metal::max(a, FLT_EPSILON)), -2.0F * c / (root + b), b > 0.0F), 0.0F);
}

inline auto tone_curve_segmented_restored(const float3 color, const Tone_curve_segmented_parameters parameters) -> float3 {
    const Segmented_curve curve = Segmented_curve::of(parameters);
    const float white = curve(float3(parameters.white)).x;
    return curve.restored(metal::max(color, 0.0F) * (white > 0.0F ? white : 1.0F));
}

inline auto tone_curve_drago_restored(const float3 color, const Tone_curve_drago_parameters parameters) -> float3 {
    constexpr uint halvings = 24U;
    constexpr float2 stops(-24.0F, 24.0F);
    const float white = white_level(parameters.statistic, parameters.white);
    const float3 shown = metal::max(color, 0.0F);
    const metal::float2x3 bounds = fold(Steps<halvings>(), metal::float2x3(float3(stops.x), float3(stops.y)), [&](const uint, const metal::float2x3 held) {
        const float3 middle = 0.5F * (held[0] + held[1]);
        const float3 light = white * metal::exp2(middle);
        const bool3 darker = log_above_one(light) < shown * drago_divisor(light, white, parameters);
        return metal::float2x3(metal::select(held[0], middle, darker), metal::select(middle, held[1], darker));
    });
    return metal::select(float3(0.0F), white * metal::exp2(0.5F * (bounds[0] + bounds[1])), shown > 0.0F);
}

inline auto tone_curve_sigmoid_restored(const float3 color, const Tone_curve_sigmoid_parameters parameters) -> float3 {
    const float floor = metal::powr(parameters.middle_gray / parameters.white, 1.0F / parameters.skew);
    const float3 paper = metal::max(metal::powr(parameters.middle_gray / metal::clamp(color, FLT_MIN, parameters.white), 1.0F / parameters.skew) - floor, FLT_EPSILON);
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

inline auto aces_fitted_restored(const float3 color, const Tone_curve_parameters) -> float3 {
    constexpr float3 numerator(2.51F, 0.03F, 0.0F);
    constexpr float3 denominator(2.43F, 0.59F, 0.14F);
    constexpr float exposure = 0.6F;
    const float3 shown = metal::saturate(color);
    const float3 a = numerator.x - denominator.x * shown;
    const float3 b = denominator.y * shown - numerator.y;
    return 2.0F * denominator.z * shown / (exposure * (metal::sqrt(b * b + 4.0F * a * denominator.z * shown) - b));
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

inline auto aces_fitted_shown(const float3 color, const Tone_curve_parameters) -> float3 {
    constexpr float numerator_quadratic = 2.51F;
    constexpr float numerator_linear = 0.03F;
    constexpr float denominator_quadratic = 2.43F;
    constexpr float denominator_linear = 0.59F;
    constexpr float denominator_constant = 0.14F;
    constexpr float quadratic = numerator_quadratic - denominator_quadratic;
    constexpr float linear = denominator_linear - numerator_linear;
    const float white = (linear + metal::sqrt(linear * linear + 4.0F * quadratic * denominator_constant)) / (2.0F * quadratic);
    const float3 exposed = 0.6F * metal::max(color, 0.0F);
    const float3 light = metal::min(exposed, white);
    const float3 mapped = light * (numerator_quadratic * light + numerator_linear) / (light * (denominator_quadratic * light + denominator_linear) + denominator_constant);
    return metal::select(mapped, float3(1.0F), exposed >= white);
}
#endif
