#pragma once

#include "../../shading/primitives.h"
#include "transfers.h"

// --- [MODELS] --------------------------------------------------------------------------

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
    rasm_metal_table_texture statistic;
    Tone_curve_parameters tone_curve;
    float white;
    float bias;
    float scale;
} Tone_curve_drago_parameters;

typedef struct Tone_curve_reinhard_extended_parameters {
    rasm_metal_table_texture statistic;
    Tone_curve_parameters tone_curve;
    float white;
} Tone_curve_reinhard_extended_parameters;

typedef struct Tone_curve_hable_parameters {
    rasm_metal_table_texture statistic;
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
    rasm_metal_table_texture log_mean;
    rasm_metal_table_texture log_maximum;
    rasm_metal_table_texture log_minimum;
    rasm_metal_table_texture mean_color;
} Photoreceptor_parameters;

typedef struct Film_parameters {
    float pre_exposure;
    packed_float3 pre_filter;
    packed_float3 scale;
    packed_float3 rotation;
    packed_float3 multiplier;
    packed_float2 log_range;
    packed_float2 toe;
    packed_float2 shoulder;
    float negative_exposure;
    float negative_density;
    packed_float3 backlight;
    float print_exposure;
    float print_density;
    uint32_t has_black_point;
    float black_point;
    packed_float3 post_filter;
    packed_float3 weights;
    float midtone_saturation;
    packed_float2 midtone_window;
    rasm_metal_packed_float4x4 extension;
    rasm_metal_packed_float4x4 back;
} Film_parameters;

static_assert(sizeof(Tone_curve_parameters) == 4U && alignof(Tone_curve_parameters) == 4U);
static_assert(sizeof(Tone_curve_sigmoid_parameters) == 24U && alignof(Tone_curve_sigmoid_parameters) == 4U);
static_assert(sizeof(Tone_curve_segmented_parameters) == 32U && alignof(Tone_curve_segmented_parameters) == 4U);
static_assert(sizeof(Tone_curve_drago_parameters) == 24U && alignof(Tone_curve_drago_parameters) == 8U);
static_assert(sizeof(Tone_curve_reinhard_extended_parameters) == 16U && alignof(Tone_curve_reinhard_extended_parameters) == 8U);
static_assert(sizeof(Tone_curve_hable_parameters) == 40U && alignof(Tone_curve_hable_parameters) == 8U);
static_assert(sizeof(Eetf_parameters) == 24U && alignof(Eetf_parameters) == 4U);
static_assert(sizeof(Photoreceptor_parameters) == 64U && alignof(Photoreceptor_parameters) == 8U);
static_assert(sizeof(Film_parameters) == 276U && alignof(Film_parameters) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto preserve_hue(const float3 input, const float3 mapped, const float preserve) -> float3 {
    const bool3 z_over_y = bool3(input.z > input.y);
    const uint3 order = metal::select(metal::select(metal::select(uint3(0U, 2U, 1U), uint3(0U, 1U, 2U), z_over_y), uint3(2U, 0U, 1U), bool3(input.x >= input.z)),
        metal::select(metal::select(uint3(2U, 1U, 0U), uint3(1U, 2U, 0U), z_over_y), uint3(1U, 0U, 2U), bool3(input.z > input.x)),
        bool3(input.x >= input.y));
    const float3 sorted = float3(input[order.x], input[order.y], input[order.z]);
    const float3 ranked = float3(mapped[order.x], mapped[order.y], mapped[order.z]);
    const float chroma = sorted.z - sorted.x;
    const float midscale = chroma != 0.0F ? (sorted.y - sorted.x) / chroma : 0.0F;
    const float naive = (1.0F - preserve) * ranked.y + preserve * (ranked.x + (ranked.z - ranked.x) * midscale);
    const float blend = sorted.x + sorted.y != 0.0F ? 2.0F * sorted.x / (sorted.x + sorted.y) : 0.0F;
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

inline auto white_level(const rasm_metal_table_texture statistic, const float value) -> float {
    const float white = metal::is_null_texture(statistic) ? value : statistic.read(uint2(0U)).x;
    return white > 0.0F ? white : 1.0F;
}

inline auto segmented(const float2 toe, const float slope, const float shoulder, const float end, const float top, const float gamma) {
    const float knee = toe.y + slope * (shoulder - toe.x);
    const float ceiling = metal::fast::powr(top, gamma);
    const float bent = metal::fast::powr(knee, gamma);
    const float2 scale = float2(metal::fast::powr(toe.y, gamma), bent - ceiling);
    const float2 reach = 1.0F / float2(toe.x, end - shoulder);
    const float2 power = float2(gamma * slope * toe.x / toe.y, gamma * slope * metal::fast::powr(knee, gamma - 1.0F) * (end - shoulder) / (ceiling - bent));
    return [toe, scale, reach, power, slope, shoulder, end, ceiling, gamma](const float x) {
        const float4 segment = metal::select(metal::select(metal::select(float4(ceiling, 0.0F, 1.0F, 1.0F), float4(ceiling, scale.y, (end - x) * reach.y, power.y), bool4(x < end)),
                                                 float4(0.0F, 1.0F, toe.y + slope * (x - toe.x), gamma),
                                                 bool4(x < shoulder)),
            float4(0.0F, scale.x, x * reach.x, power.x),
            bool4(x < toe.x));
        return segment.x + segment.y * metal::fast::powr(segment.z, segment.w);
    };
}

inline auto tone_curve_sigmoid_applied(const float3 color, const Tone_curve_sigmoid_parameters parameters) -> float3 {
    const float ceiling = metal::fast::log(parameters.middle_gray / parameters.white) / parameters.skew;
    const float3 film =
        parameters.exponent > 0.0F ? parameters.exponent * metal::fast::log((parameters.offset + metal::max(color, 0.0F)) * (1.0F / (parameters.offset + parameters.middle_gray))) : float3(0.0F);
    const float3 paper = metal::fast::log(1.0F - metal::fast::exp(ceiling)) - film;
    const float3 mapped = metal::min(
        parameters.white, parameters.middle_gray * metal::fast::exp(-parameters.skew * (metal::max(ceiling, paper) + metal::fast::log(1.0F + metal::fast::exp(-metal::abs(ceiling - paper))))));
    return tone_curve_graded(color, mapped, parameters.tone_curve);
}

inline auto tone_curve_segmented_applied(const float3 color, const Tone_curve_segmented_parameters parameters) -> float3 {
    const auto curve = segmented(float2(parameters.toe), 1.0F, parameters.shoulder, parameters.end, parameters.top, parameters.gamma);
    const float3 light = metal::max(color, 0.0F);
    return tone_curve_graded(color, float3(curve(light.r), curve(light.g), curve(light.b)) * (1.0F / curve(parameters.white)), parameters.tone_curve);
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
    const float3 mapped = parameters.scale * log1p(light) / (log1p(white) / M_LN10_F * metal::fast::log(2.0F + 8.0F * metal::fast::powr(light * (1.0F / white), -metal::log2(parameters.bias))));
    return tone_curve_graded(color, mapped, parameters.tone_curve);
}

inline auto tone_curve_reinhard_applied(const float3 color, const Tone_curve_parameters parameters) -> float3 { return tone_curve_graded(color, color / (1.0F + metal::abs(color)), parameters); }

inline auto aces_fitted_applied(const float3 light) -> float3 { return metal::saturate(light * (2.51F * light + 0.03F) / (light * (2.43F * light + 0.59F) + 0.14F)); }

inline auto tone_curve_reinhard_extended_applied(const float3 color, const Tone_curve_reinhard_extended_parameters parameters) -> float3 {
    const float inverse = 1.0F / white_level(parameters.statistic, parameters.white);
    const float3 magnitude = metal::abs(color);
    const float3 compressed = color / (1.0F + magnitude);
    return tone_curve_graded(color, metal::fma(compressed * inverse, magnitude * inverse, compressed), parameters.tone_curve);
}

inline auto tone_curve_hable_applied(const float3 color, const Tone_curve_hable_parameters parameters) -> float3 {
    const auto raw = [&](const auto x) {
        return (x * (parameters.a * x + parameters.c * parameters.b) + parameters.d * parameters.e) / (x * (parameters.a * x + parameters.b) + parameters.d * parameters.f)
               - parameters.e / parameters.f;
    };
    const float normalizer = raw(white_level(parameters.statistic, parameters.white));
    return tone_curve_graded(color, raw(color) * (1.0F / (normalizer != 0.0F ? normalizer : 1.0F)), parameters.tone_curve);
}

inline auto eetf_applied(const float3 color, const Eetf_parameters parameters) -> float3 {
    const float fitted = metal::min(parameters.peak, parameters.source) / parameters.signal.white;
    const float3 levels = pq_encoded(float3(parameters.source / parameters.signal.white, fitted, parameters.black * fitted), parameters.signal);
    const float ceiling = levels.x;
    const float peak = metal::min(levels.y / levels.x, 1.0F);
    const float floor = levels.z / levels.x;
    const float start = (1.0F + parameters.knee_offset) * peak - parameters.knee_offset;
    const float power = metal::min(1.0F / floor, 4.0F);
    const float gain = 1.0F / (1.0F + floor / peak * metal::fast::powr(1.0F - peak, power));
    const float3 code = metal::clamp(pq_encoded(color, parameters.signal) / ceiling, 0.0F, 1.0F);
    const float3 t = (code - start) / (1.0F - start);
    const float3 rolled = (2.0F * t * t * t - 3.0F * t * t + 1.0F) * start + (t * t * t - 2.0F * t * t + t) * (1.0F - start) + (3.0F * t * t - 2.0F * t * t * t) * peak;
    const float3 knee = metal::select(code, rolled, code > start);
    const float3 toe = metal::fast::powr(metal::max(1.0F - knee, 0.0F), power);
    return pq_decoded(metal::clamp(gain * (knee + floor * toe - floor) + floor, floor, peak) * ceiling, parameters.signal);
}

inline auto negative_desaturation_applied(const float3 color) -> float3 {
    const float average = metal::max((color.r + color.g + color.b) / 3.0F, 0.0F);
    const float least = metal::min3(color.r, color.g, color.b);
    return metal::mix(color, float3(average), least < 0.0F ? -least / (average - least) : 0.0F);
}

inline auto pbr_neutral_applied(const float3 color) -> float3 {
    constexpr float fresnel = 0.04F;
    constexpr float specular = 0.8F - fresnel;
    constexpr float desaturation = 0.15F;
    const float least = metal::min3(color.r, color.g, color.b);
    const float3 shifted = color - (least < 2.0F * fresnel ? least - least * least / (4.0F * fresnel) : fresnel);
    const float peak = metal::max3(shifted.r, shifted.g, shifted.b);
    const float compressed = 1.0F - (1.0F - specular) * (1.0F - specular) / (peak + (1.0F - specular) - specular);
    return peak < specular ? shifted : metal::mix(shifted * (compressed / peak), float3(compressed), 1.0F - 1.0F / (desaturation * (peak - compressed) + 1.0F));
}

inline auto photoreceptor_applied(const float3 color, const Photoreceptor_parameters parameters) -> float3 {
    const auto measured = [&]() {
        const float mean = parameters.log_mean.read(uint2(0U)).x;
        const float highest = parameters.log_maximum.read(uint2(0U)).x;
        const float lowest = parameters.log_minimum.read(uint2(0U)).x;
        return highest <= lowest ? 1.0F : 0.3F + 0.7F * metal::fast::powr((highest - mean) / (highest - lowest), 1.4F);
    };
    const float3 weights = float3(parameters.luminance);
    const float3 mean = parameters.mean_color.read(uint2(0U)).rgb;
    const float power = parameters.has_contrast != 0U ? parameters.contrast : measured();
    const float3 global = metal::mix(float3(metal::dot(weights, mean)), mean, parameters.chromatic);
    const float3 total =
        color + metal::fast::powr(metal::fast::exp(-parameters.intensity) * metal::mix(global, metal::mix(float3(metal::dot(weights, color)), color, parameters.chromatic), parameters.light), power);
    return metal::select(color / total, float3(0.0F), total == 0.0F);
}

inline auto film_applied(const float3 color, const Film_parameters parameters) -> float3 {
    constexpr float unlifted = 1e-4F;
    const float2 range = float2(parameters.log_range);
    const float2 toe = float2(parameters.toe);
    const float2 shoulder = float2(parameters.shoulder);
    const auto curve = segmented(toe, (shoulder.y - toe.y) / (shoulder.x - toe.x), shoulder.x, 1.0F, 1.0F, 1.0F);
    const float lift = metal::exp2(range.x);
    const float span = 1.0F / (range.y - range.x);
    const float unit = 1.0F / curve(1.0F);
    const auto transmitted = [&](const float3 stimulus, const float density) {
        const float3 exposure = metal::clamp((metal::log2(stimulus + lift) - range.x) * span, 0.0F, 1.0F);
        return metal::exp2(-density * (float3(curve(exposure.r), curve(exposure.g), curve(exposure.b)) * unit));
    };
    const metal::float4x4 extension = transform(parameters.extension);
    const float3 weights = float3(parameters.weights) * (1.0F / (parameters.weights.x + parameters.weights.y + parameters.weights.z));
    const float3 backlight = (extension * float4(float3(parameters.backlight), 1.0F)).xyz * metal::exp2(parameters.print_exposure);
    const float3 cap = transmitted(backlight * metal::exp2(-parameters.negative_density), parameters.print_density);
    const float black = metal::min(parameters.has_black_point != 0U ? parameters.black_point / 1000.0F : metal::dot(transmitted(backlight, parameters.print_density) / cap, weights), 0.999F);
    const float3 negative = (extension * float4(color * float3(parameters.pre_filter) * metal::exp2(parameters.pre_exposure), 1.0F)).xyz * metal::exp2(parameters.negative_exposure);
    const float3 printed = transmitted(backlight * transmitted(negative, parameters.negative_density), parameters.print_density) / cap;
    const float mono = metal::dot(printed, weights);
    const float3 offset = printed * metal::select(metal::clamp((mono - black) / (1.0F - black), 0.0F, 1.0F) / mono, 1.0F, mono < unlifted);
    const float3 clipped = metal::clamp((transform(parameters.back) * float4(offset, 1.0F)).xyz * float3(parameters.post_filter), 0.0F, 1.0F);
    const float most = metal::max3(clipped.r, clipped.g, clipped.b);
    const float least = metal::min3(clipped.r, clipped.g, clipped.b);
    return metal::mix(clipped,
        most - (most - clipped) * metal::fmin(parameters.midtone_saturation, most / (most - least)),
        metal::max(1.0F - metal::abs(metal::dot(clipped, weights) - parameters.midtone_window.x) / parameters.midtone_window.y, 0.0F));
}
#endif
