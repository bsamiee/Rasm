#pragma once

#include "metal/shaders/color/transfers.h"
#include "metal/shaders/shared/shader_types.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct White_level_parameters {
    float value;
    rasm_metal_table_texture statistic;
} White_level_parameters;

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
    Tone_curve_parameters tone_curve;
    float bias;
    White_level_parameters white;
    float scale;
} Tone_curve_drago_parameters;

typedef struct Tone_curve_reinhard_extended_parameters {
    Tone_curve_parameters tone_curve;
    White_level_parameters white;
} Tone_curve_reinhard_extended_parameters;

typedef struct Tone_curve_hable_parameters {
    Tone_curve_parameters tone_curve;
    float a;
    float b;
    float c;
    float d;
    float e;
    float f;
    White_level_parameters white;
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

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto preserve_hue(const float3 input, const float3 mapped, const float preserve) -> float3 {
    const uint3 order = input.x >= input.y ? (input.y > input.z   ? uint3(2U, 1U, 0U)
                                              : input.z > input.x ? uint3(1U, 0U, 2U)
                                              : input.z > input.y ? uint3(1U, 2U, 0U)
                                                                  : uint3(2U, 1U, 0U))
                                           : (input.x >= input.z  ? uint3(2U, 0U, 1U)
                                              : input.z > input.y ? uint3(0U, 1U, 2U)
                                                                  : uint3(0U, 2U, 1U));
    const float chroma = input[order.z] - input[order.x];
    const float midscale = chroma != 0.0F ? (input[order.y] - input[order.x]) / chroma : 0.0F;
    const float naive = (1.0F - preserve) * mapped[order.y] + preserve * (mapped[order.x] + (mapped[order.z] - mapped[order.x]) * midscale);
    const float blend = input[order.x] + input[order.y] != 0.0F ? 2.0F * input[order.x] / (input[order.x] + input[order.y]) : 0.0F;
    const float target = blend * (mapped.x + mapped.y + mapped.z) + (1.0F - blend) * (mapped[order.x] + naive + mapped[order.z]);
    const bool lowered = naive <= mapped[order.y];
    const float corrected =
        lowered ? ((1.0F - preserve) * mapped[order.y] + preserve * (midscale * mapped[order.z] + (1.0F - midscale) * (target - mapped[order.z]))) / (1.0F + preserve * (1.0F - midscale))
                : ((1.0F - preserve) * mapped[order.y] + preserve * (mapped[order.x] * (1.0F - midscale) + midscale * (target - mapped[order.x]))) / (1.0F + preserve * midscale);
    const float3 placed = lowered ? float3(target - mapped[order.z] - corrected, corrected, mapped[order.z]) : float3(mapped[order.x], corrected, target - mapped[order.x] - corrected);
    const uint3 channels = uint3(0U, 1U, 2U);
    return metal::select(metal::select(float3(placed.z), float3(placed.y), channels == order.y), float3(placed.x), channels == order.x);
}

inline auto tone_curve_graded(const float3 input, const float3 mapped, const device Tone_curve_parameters& parameters) -> float3 {
    return parameters.preserve_hue == 0.0F ? mapped : preserve_hue(input, mapped, parameters.preserve_hue);
}

inline auto white_level(const device White_level_parameters& level) -> float {
    const float white = metal::is_null_texture(level.statistic) ? level.value : level.statistic.read(uint2(0U)).x;
    return white > 0.0F ? white : 1.0F;
}

template <typename T>
inline auto log1p_compensated(const T x) -> T {
    const T shifted = 1.0F + x;
    return metal::select(metal::log(shifted) * (x / (shifted - 1.0F)), x, shifted == 1.0F);
}

inline auto segmented_raw(const float x, const float2 toe, const float slope, const float shoulder, const float end, const float top, const float gamma) -> float {
    const float knee = toe.y + slope * (shoulder - toe.x);
    const float ceiling = metal::powr(top, gamma);
    const float bent = metal::powr(knee, gamma);
    return x < toe.x      ? metal::powr(toe.y, gamma) * metal::powr(x / toe.x, gamma * slope * toe.x / toe.y)
           : x < shoulder ? metal::powr(toe.y + slope * (x - toe.x), gamma)
           : x < end      ? ceiling - (ceiling - bent) * metal::powr((end - x) / (end - shoulder), gamma * slope * metal::powr(knee, gamma - 1.0F) * (end - shoulder) / (ceiling - bent))
                          : ceiling;
}

inline auto segmented_curve(const float3 x, const float2 toe, const float slope, const float shoulder, const float end, const float top, const float gamma, const float white) -> float3 {
    const float3 bounded = metal::max(x, 0.0F);
    return float3(segmented_raw(bounded.r, toe, slope, shoulder, end, top, gamma),
                  segmented_raw(bounded.g, toe, slope, shoulder, end, top, gamma),
                  segmented_raw(bounded.b, toe, slope, shoulder, end, top, gamma))
           / segmented_raw(white, toe, slope, shoulder, end, top, gamma);
}

inline auto tone_curve_sigmoid_applied(const float3 color, const device Tone_curve_sigmoid_parameters& parameters) -> float3 {
    const float ceiling = metal::log(parameters.middle_gray / parameters.white) / parameters.skew;
    const float3 film = parameters.exponent > 0.0F ? parameters.exponent * metal::log((parameters.offset + metal::max(color, 0.0F)) / (parameters.offset + parameters.middle_gray)) : float3(0.0F);
    const float3 paper = metal::log(1.0F - metal::exp(ceiling)) - film;
    const float3 mapped =
        metal::min(parameters.white, parameters.middle_gray * metal::exp(-parameters.skew * (metal::max(ceiling, paper) + metal::log(1.0F + metal::exp(-metal::abs(ceiling - paper))))));
    return tone_curve_graded(color, mapped, parameters.tone_curve);
}

inline auto tone_curve_segmented_applied(const float3 color, const device Tone_curve_segmented_parameters& parameters) -> float3 {
    return tone_curve_graded(
        color, segmented_curve(color, float2(parameters.toe), 1.0F, parameters.shoulder, parameters.end, parameters.top, parameters.gamma, parameters.white), parameters.tone_curve);
}

inline auto tone_curve_drago_applied(const float3 color, const device Tone_curve_drago_parameters& parameters) -> float3 {
    const float white = white_level(parameters.white);
    const float3 light = metal::max(color, 0.0F);
    const float3 mapped =
        parameters.scale * log1p_compensated(light) / (log1p_compensated(white) / M_LN10_F * metal::log(2.0F + 8.0F * metal::powr(light / white, metal::log(parameters.bias) / metal::log(0.5F))));
    return tone_curve_graded(color, mapped, parameters.tone_curve);
}

inline auto tone_curve_reinhard_applied(const float3 color, const device Tone_curve_parameters& parameters) -> float3 {
    return tone_curve_graded(color, color / (1.0F + metal::abs(color)), parameters);
}

inline auto tone_curve_reinhard_extended_applied(const float3 color, const device Tone_curve_reinhard_extended_parameters& parameters) -> float3 {
    const float white = white_level(parameters.white);
    const float3 magnitude = metal::abs(color);
    const float3 compressed = color / (1.0F + magnitude);
    return tone_curve_graded(color, metal::fma(compressed / white, magnitude / white, compressed), parameters.tone_curve);
}

template <typename T>
inline auto hable_raw(const device Tone_curve_hable_parameters& parameters, const T x) -> T {
    return (x * (parameters.a * x + parameters.c * parameters.b) + parameters.d * parameters.e) / (x * (parameters.a * x + parameters.b) + parameters.d * parameters.f) - parameters.e / parameters.f;
}

inline auto tone_curve_hable_applied(const float3 color, const device Tone_curve_hable_parameters& parameters) -> float3 {
    const float normalizer = hable_raw(parameters, white_level(parameters.white));
    return tone_curve_graded(color, hable_raw(parameters, color) / (normalizer != 0.0F ? normalizer : 1.0F), parameters.tone_curve);
}

inline auto eetf_applied(const float3 color, const device Eetf_parameters& parameters) -> float3 {
    const float fitted = metal::min(parameters.peak, parameters.source) / parameters.signal.white;
    const float3 levels = pq_encoded(float3(parameters.source / parameters.signal.white, fitted, parameters.black * fitted), parameters.signal);
    const float ceiling = levels.x;
    const float peak = levels.y / levels.x;
    const float floor = levels.z / levels.x;
    const float start = (1.0F + parameters.knee_offset) * peak - parameters.knee_offset;
    const float power = metal::min(1.0F / floor, 4.0F);
    const float gain = 1.0F / (1.0F + floor / peak * metal::powr(1.0F - peak, power));
    const float3 code = metal::clamp(pq_encoded(color, parameters.signal) / ceiling, 0.0F, 1.0F);
    const float3 t = (code - start) / (1.0F - start);
    const float3 rolled = (2.0F * t * t * t - 3.0F * t * t + 1.0F) * start + (t * t * t - 2.0F * t * t + t) * (1.0F - start) + (3.0F * t * t - 2.0F * t * t * t) * peak;
    const float3 knee = metal::select(code, rolled, code > start);
    return pq_decoded(metal::clamp(gain * (knee + floor * metal::powr(1.0F - knee, power) - floor) + floor, floor, peak) * ceiling, parameters.signal);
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

inline auto photoreceptor_contrast(const device Photoreceptor_parameters& parameters) -> float {
    const float mean = parameters.log_mean.read(uint2(0U)).x;
    const float highest = parameters.log_maximum.read(uint2(0U)).x;
    const float lowest = parameters.log_minimum.read(uint2(0U)).x;
    return highest <= lowest ? 1.0F : 0.3F + 0.7F * metal::powr((highest - mean) / (highest - lowest), 1.4F);
}

inline auto photoreceptor_applied(const float3 color, const device Photoreceptor_parameters& parameters) -> float3 {
    const float3 weights = float3(parameters.luminance);
    const float3 mean = parameters.mean_color.read(uint2(0U)).rgb;
    const float power = parameters.has_contrast != 0U ? parameters.contrast : photoreceptor_contrast(parameters);
    const float3 global = metal::mix(float3(metal::dot(weights, mean)), mean, parameters.chromatic);
    const float3 total =
        color + metal::powr(metal::exp(-parameters.intensity) * metal::mix(global, metal::mix(float3(metal::dot(weights, color)), color, parameters.chromatic), parameters.light), power);
    return metal::select(color / total, float3(0.0F), total == 0.0F);
}

inline auto film_transmitted(const device Film_parameters& parameters, const float3 stimulus, const float density) -> float3 {
    const float2 range = float2(parameters.log_range);
    const float2 toe = float2(parameters.toe);
    const float2 shoulder = float2(parameters.shoulder);
    const float3 exposure = metal::clamp((metal::log2(stimulus + metal::exp2(range.x)) - range.x) / (range.y - range.x), 0.0F, 1.0F);
    return metal::exp2(-density * segmented_curve(exposure, toe, (shoulder.y - toe.y) / (shoulder.x - toe.x), shoulder.x, 1.0F, 1.0F, 1.0F, 1.0F));
}

inline auto film_applied(const float3 color, const device Film_parameters& parameters) -> float3 {
    constexpr float unlifted = 1e-4F;
    const metal::float4x4 extension = transform(parameters.extension);
    const float3 weights = float3(parameters.weights) / (parameters.weights.x + parameters.weights.y + parameters.weights.z);
    const float3 backlight = (extension * float4(float3(parameters.backlight), 1.0F)).xyz * metal::exp2(parameters.print_exposure);
    const float3 cap = film_transmitted(parameters, backlight * metal::exp2(-parameters.negative_density), parameters.print_density);
    const float black =
        metal::min(parameters.has_black_point != 0U ? parameters.black_point / 1000.0F : metal::dot(film_transmitted(parameters, backlight, parameters.print_density) / cap, weights), 0.999F);
    const float3 negative = (extension * float4(color * float3(parameters.pre_filter) * metal::exp2(parameters.pre_exposure), 1.0F)).xyz * metal::exp2(parameters.negative_exposure);
    const float3 printed = film_transmitted(parameters, backlight * film_transmitted(parameters, negative, parameters.negative_density), parameters.print_density) / cap;
    const float mono = metal::dot(printed, weights);
    const float3 offset = mono < unlifted ? printed : printed * (metal::clamp((mono - black) / (1.0F - black), 0.0F, 1.0F) / mono);
    const float3 clipped = metal::clamp((transform(parameters.back) * float4(offset, 1.0F)).xyz * float3(parameters.post_filter), 0.0F, 1.0F);
    const float most = metal::max3(clipped.r, clipped.g, clipped.b);
    const float least = metal::min3(clipped.r, clipped.g, clipped.b);
    return metal::mix(clipped,
                      most - (most - clipped) * metal::fmin(parameters.midtone_saturation, most / (most - least)),
                      metal::max(1.0F - metal::abs(metal::dot(clipped, weights) - parameters.midtone_window.x) / parameters.midtone_window.y, 0.0F));
}
#endif
