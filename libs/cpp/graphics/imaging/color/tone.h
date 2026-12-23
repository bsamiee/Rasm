#pragma once

#include "../../shading/primitives.h"
#include "transfers.h"

#ifdef __METAL_VERSION__
#include "luts.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Tone_curve_parameters {
    float preserve_hue;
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

typedef struct Film_density_parameters {
    float fog;
    float log_floor;
    float inverse_latitude;
    packed_float2 toe;
    packed_float2 shoulder;
    float toe_power;
    float shoulder_power;
    float slope;
    float density;
} Film_density_parameters;

typedef struct Film_parameters {
    Film_density_parameters negative;
    Film_density_parameters print;
    packed_float3 backlight;
    packed_float3 print_scale;
    packed_float3 weights;
    float black_point;
    float midtone_saturation;
    packed_float2 midtone_window;
    metal_packed_float4x4 exposure;
    metal_packed_float4x4 returned;
} Film_parameters;

static_assert(sizeof(Tone_curve_parameters) == 4U && alignof(Tone_curve_parameters) == 4U);
static_assert(sizeof(Tone_curve_sigmoid_parameters) == 24U && alignof(Tone_curve_sigmoid_parameters) == 4U);
static_assert(sizeof(Tone_curve_segmented_parameters) == 32U && alignof(Tone_curve_segmented_parameters) == 4U);
static_assert(sizeof(Tone_curve_drago_parameters) == 24U && alignof(Tone_curve_drago_parameters) == 8U);
static_assert(sizeof(Tone_curve_reinhard_extended_parameters) == 16U && alignof(Tone_curve_reinhard_extended_parameters) == 8U);
static_assert(sizeof(Tone_curve_hable_parameters) == 40U && alignof(Tone_curve_hable_parameters) == 8U);
static_assert(sizeof(Eetf_parameters) == 24U && alignof(Eetf_parameters) == 4U);
static_assert(sizeof(Photoreceptor_parameters) == 64U && alignof(Photoreceptor_parameters) == 8U);
static_assert(sizeof(Film_density_parameters) == 44U && alignof(Film_density_parameters) == 4U);
static_assert(sizeof(Film_parameters) == 268U && alignof(Film_parameters) == 4U);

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

inline auto observed_statistic(const metal_table_texture statistic) -> float4 {
    const float4 sample = metal::is_null_texture(statistic) ? float4(0.0F) : statistic.read(uint2(0U));
    return sample.a > 0.0F && present(sample) ? sample : float4(0.0F);
}

inline auto white_level(const metal_table_texture statistic, const float value) -> float {
    const float measured = observed_statistic(statistic).r;
    const float white = measured > 0.0F ? measured : value;
    return white > 0.0F && metal::isfinite(white) ? white : 1.0F;
}

inline auto segmented(const float2 toe, const float slope, const float shoulder, const float end, const float top, const float gamma) {
    const float knee = toe.y + slope * (shoulder - toe.x);
    const float ceiling = metal::fast::powr(top, gamma);
    const float bent = metal::fast::powr(knee, gamma);
    const float2 scale = float2(metal::fast::powr(toe.y, gamma), bent - ceiling);
    const float2 span(toe.x, end - shoulder);
    const float2 reach = safe_div(float2(1.0F), span);
    const float2 power = safe_div(gamma * slope * span * float2(1.0F, metal::fast::powr(knee, gamma - 1.0F)), float2(toe.y, ceiling - bent), float2(1.0F));
    return [toe, scale, reach, power, slope, shoulder, end, ceiling, gamma](const float x) {
        const float4 segment = x < toe.x      ? float4(0.0F, scale.x, x * reach.x, power.x)
                               : x < shoulder ? float4(0.0F, 1.0F, toe.y + slope * (x - toe.x), gamma)
                               : x < end      ? float4(ceiling, scale.y, (end - x) * reach.y, power.y)
                                              : float4(ceiling, 0.0F, 1.0F, 1.0F);
        return metal::fma(segment.y, metal::powr(metal::max(segment.z, 0.0F), segment.w), segment.x);
    };
}

inline auto tone_curve_sigmoid_applied(const float3 color, const Tone_curve_sigmoid_parameters parameters) -> float3 {
    const float ceiling = metal::fast::log(parameters.middle_gray / parameters.white) / parameters.skew;
    const float3 film =
        parameters.exponent > 0.0F ? parameters.exponent * (metal::log(parameters.offset + metal::max(color, 0.0F)) - metal::log(parameters.offset + parameters.middle_gray)) : float3(0.0F);
    const float3 paper = metal::fast::log(1.0F - metal::fast::exp(ceiling)) - film;
    const float3 mapped = metal::min(
        parameters.white, parameters.middle_gray * metal::fast::exp(-parameters.skew * (metal::max(ceiling, paper) + metal::fast::log(1.0F + metal::fast::exp(-metal::abs(ceiling - paper))))));
    return tone_curve_graded(color, mapped, parameters.tone_curve);
}

inline auto tone_curve_segmented_applied(const float3 color, const Tone_curve_segmented_parameters parameters) -> float3 {
    const auto curve = segmented(float2(parameters.toe), 1.0F, parameters.shoulder, parameters.end, parameters.top, parameters.gamma);
    const float3 light = metal::max(color, 0.0F);
    const float white = curve(parameters.white);
    const float3 mapped = float3(curve(light.r), curve(light.g), curve(light.b));
    return tone_curve_graded(color, white > 0.0F ? mapped / white : mapped, parameters.tone_curve);
}

inline auto tone_curve_drago_applied(const float3 color, const Tone_curve_drago_parameters parameters) -> float3 {
    const auto log1p = [](const auto x) {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
        const auto shifted = 1.0F + x;
        return metal::select(metal::precise::log(shifted) * (x / (shifted - 1.0F)), x, shifted == 1.0F);
    };
    const float white = white_level(parameters.statistic, parameters.white);
    const float3 light = metal::max(color, 0.0F);
    const float power = -metal::log2(parameters.bias);
    const float3 log_ratio = power > 0.0F ? power * (metal::log(light) - metal::log(white)) : float3(0.0F);
    const float3 argument = log_ratio + 2.0F * M_LN2_F;
    const float3 denominator = M_LN2_F + metal::max(argument, 0.0F) + log1p(metal::exp(-metal::abs(argument)));
    const float3 mapped = parameters.scale * (log1p(light) / (log1p(white) / M_LN10_F * denominator));
    return tone_curve_graded(color, mapped, parameters.tone_curve);
}

inline auto tone_curve_reinhard_applied(const float3 color, const Tone_curve_parameters parameters) -> float3 { return tone_curve_graded(color, color / (1.0F + metal::abs(color)), parameters); }

inline auto tone_curve_reinhard_extended_applied(const float3 color, const Tone_curve_reinhard_extended_parameters parameters) -> float3 {
    const float inverse = 1.0F / white_level(parameters.statistic, parameters.white);
    const float3 magnitude = metal::abs(color);
    const float3 compressed = color / (1.0F + magnitude);
    return tone_curve_graded(color, metal::fma(compressed * inverse, magnitude * inverse, compressed), parameters.tone_curve);
}

inline auto tone_curve_hable_applied(const float3 color, const Tone_curve_hable_parameters parameters) -> float3 {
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
    return tone_curve_graded(color, raw(metal::max(color, 0.0F)) * (1.0F / (normalizer != 0.0F ? normalizer : 1.0F)), parameters.tone_curve);
}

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

inline auto pbr_neutral_applied(const float3 color) -> float3 {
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

inline auto aces_fitted_applied(const float3 color) -> float3 {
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

inline auto film_transmitted(const float3 light, const Film_density_parameters film) -> float3 {
    const float3 exposure = metal::saturate((metal::log2(metal::max(light, 0.0F) + film.fog) - film.log_floor) * film.inverse_latitude);
    const bool3 toe = exposure < film.toe.x;
    const bool3 shoulder = exposure >= film.shoulder.x;
    const float3 distance = metal::select(safe_div(1.0F - exposure, float3(1.0F - film.shoulder.x)), safe_div(exposure, float3(film.toe.x)), toe);
    const float3 power = metal::select(float3(film.shoulder_power), float3(film.toe_power), toe);
    const float3 bent = metal::fast::powr(metal::select(float3(1.0F), distance, toe | shoulder), power);
    const float3 linear = metal::fma(float3(film.slope), exposure - film.toe.x, float3(film.toe.y));
    const float3 response = metal::select(metal::select(linear, 1.0F - (1.0F - film.shoulder.y) * bent, shoulder), film.toe.y * bent, toe);
    return metal::fast::exp2(-film.density * response);
}

inline auto film_applied(const float3 color, const Film_parameters parameters) -> float3 {
    const float3 weights = float3(parameters.weights);
    const float3 exposure = (transform(parameters.exposure) * float4(metal::max(color, 0.0F), 1.0F)).xyz;
    const float3 printed = film_transmitted(float3(parameters.backlight) * film_transmitted(exposure, parameters.negative), parameters.print) * float3(parameters.print_scale);
    const float mono = metal::dot(printed, weights);
    const float level = metal::saturate((mono - parameters.black_point) / (1.0F - parameters.black_point));
    const float3 offset = level >= mono ? printed + (level - mono) : printed * (mono > 0.0F ? level / mono : 0.0F);
    const float3 clipped = metal::saturate((transform(parameters.returned) * float4(offset, 1.0F)).xyz);
    const float most = metal::max3(clipped.r, clipped.g, clipped.b);
    const float least = metal::min3(clipped.r, clipped.g, clipped.b);
    const float midtone = parameters.midtone_window.y > 0.0F ? metal::max(1.0F - metal::abs(metal::dot(clipped, weights) - parameters.midtone_window.x) / parameters.midtone_window.y, 0.0F) : 0.0F;
    return metal::mix(clipped, most - (most - clipped) * (most > least ? metal::min(parameters.midtone_saturation, most / (most - least)) : 1.0F), midtone);
}
#endif
