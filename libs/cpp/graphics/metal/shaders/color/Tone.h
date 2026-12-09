#pragma once

#include "metal/shaders/color/transfers.h"
#include "metal/shaders/shared/shader_types.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct WhiteLevelParameters {
    float Value;
    TableTexture Statistic;
} WhiteLevelParameters;

typedef struct ToneCurveParameters {
    float PreserveHue;
} ToneCurveParameters;

typedef struct ToneCurveSigmoidParameters {
    ToneCurveParameters ToneCurve;
    float White;
    float Offset;
    float Exponent;
    float Skew;
    float MiddleGray;
} ToneCurveSigmoidParameters;

typedef struct ToneCurveSegmentedParameters {
    ToneCurveParameters ToneCurve;
    packed_float2 Toe;
    float Shoulder;
    float End;
    float Top;
    float Gamma;
    float White;
} ToneCurveSegmentedParameters;

typedef struct ToneCurveDragoParameters {
    ToneCurveParameters ToneCurve;
    float Bias;
    WhiteLevelParameters White;
    float Scale;
} ToneCurveDragoParameters;

typedef struct ToneCurveReinhardExtendedParameters {
    ToneCurveParameters ToneCurve;
    WhiteLevelParameters White;
} ToneCurveReinhardExtendedParameters;

typedef struct ToneCurveHableParameters {
    ToneCurveParameters ToneCurve;
    float A;
    float B;
    float C;
    float D;
    float E;
    float F;
    WhiteLevelParameters White;
} ToneCurveHableParameters;

typedef struct EetfParameters {
    float Source;
    float Peak;
    float Black;
    float KneeOffset;
    DynamicRangeParameters Signal;
} EetfParameters;

typedef struct PhotoreceptorParameters {
    float Intensity;
    uint32_t HasContrast;
    float Contrast;
    float Light;
    float Chromatic;
    packed_float3 Luminance;
    TableTexture LogMean;
    TableTexture LogMaximum;
    TableTexture LogMinimum;
    TableTexture MeanColor;
} PhotoreceptorParameters;

typedef struct FilmParameters {
    float PreExposure;
    packed_float3 PreFilter;
    packed_float3 Scale;
    packed_float3 Rotation;
    packed_float3 Multiplier;
    packed_float2 LogRange;
    packed_float2 Toe;
    packed_float2 Shoulder;
    float NegativeExposure;
    float NegativeDensity;
    packed_float3 Backlight;
    float PrintExposure;
    float PrintDensity;
    uint32_t HasBlackPoint;
    float BlackPoint;
    packed_float3 PostFilter;
    packed_float3 Weights;
    float MidtoneSaturation;
    packed_float2 MidtoneWindow;
    packed_float4x4 Extension;
    packed_float4x4 Back;
} FilmParameters;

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

inline auto tone_curve_graded(const float3 input, const float3 mapped, const device ToneCurveParameters& parameters) -> float3 {
    return parameters.PreserveHue == 0.0F ? mapped : preserve_hue(input, mapped, parameters.PreserveHue);
}

inline auto white_level(const device WhiteLevelParameters& level) -> float {
    const float white = metal::is_null_texture(level.Statistic) ? level.Value : level.Statistic.read(uint2(0U)).x;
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

inline auto tone_curve_sigmoid_applied(const float3 color, const device ToneCurveSigmoidParameters& parameters) -> float3 {
    const float ceiling = metal::log(parameters.MiddleGray / parameters.White) / parameters.Skew;
    const float3 film = parameters.Exponent > 0.0F ? parameters.Exponent * metal::log((parameters.Offset + metal::max(color, 0.0F)) / (parameters.Offset + parameters.MiddleGray)) : float3(0.0F);
    const float3 paper = metal::log(1.0F - metal::exp(ceiling)) - film;
    const float3 mapped =
        metal::min(parameters.White, parameters.MiddleGray * metal::exp(-parameters.Skew * (metal::max(ceiling, paper) + metal::log(1.0F + metal::exp(-metal::abs(ceiling - paper))))));
    return tone_curve_graded(color, mapped, parameters.ToneCurve);
}

inline auto tone_curve_segmented_applied(const float3 color, const device ToneCurveSegmentedParameters& parameters) -> float3 {
    return tone_curve_graded(
        color, segmented_curve(color, float2(parameters.Toe), 1.0F, parameters.Shoulder, parameters.End, parameters.Top, parameters.Gamma, parameters.White), parameters.ToneCurve);
}

inline auto tone_curve_drago_applied(const float3 color, const device ToneCurveDragoParameters& parameters) -> float3 {
    const float white = white_level(parameters.White);
    const float3 light = metal::max(color, 0.0F);
    const float3 mapped =
        parameters.Scale * log1p_compensated(light) / (log1p_compensated(white) / M_LN10_F * metal::log(2.0F + 8.0F * metal::powr(light / white, metal::log(parameters.Bias) / metal::log(0.5F))));
    return tone_curve_graded(color, mapped, parameters.ToneCurve);
}

inline auto tone_curve_reinhard_applied(const float3 color, const device ToneCurveParameters& parameters) -> float3 { return tone_curve_graded(color, color / (1.0F + metal::abs(color)), parameters); }

inline auto tone_curve_reinhard_extended_applied(const float3 color, const device ToneCurveReinhardExtendedParameters& parameters) -> float3 {
    const float white = white_level(parameters.White);
    const float3 magnitude = metal::abs(color);
    const float3 compressed = color / (1.0F + magnitude);
    return tone_curve_graded(color, metal::fma(compressed / white, magnitude / white, compressed), parameters.ToneCurve);
}

template <typename T>
inline auto hable_raw(const device ToneCurveHableParameters& parameters, const T x) -> T {
    return (x * (parameters.A * x + parameters.C * parameters.B) + parameters.D * parameters.E) / (x * (parameters.A * x + parameters.B) + parameters.D * parameters.F) - parameters.E / parameters.F;
}

inline auto tone_curve_hable_applied(const float3 color, const device ToneCurveHableParameters& parameters) -> float3 {
    const float normalizer = hable_raw(parameters, white_level(parameters.White));
    return tone_curve_graded(color, hable_raw(parameters, color) / (normalizer != 0.0F ? normalizer : 1.0F), parameters.ToneCurve);
}

inline auto eetf_applied(const float3 color, const device EetfParameters& parameters) -> float3 {
    const float fitted = metal::min(parameters.Peak, parameters.Source) / parameters.Signal.White;
    const float3 levels = pq_encoded(float3(parameters.Source / parameters.Signal.White, fitted, parameters.Black * fitted), parameters.Signal);
    const float ceiling = levels.x;
    const float peak = levels.y / levels.x;
    const float floor = levels.z / levels.x;
    const float start = (1.0F + parameters.KneeOffset) * peak - parameters.KneeOffset;
    const float power = metal::min(1.0F / floor, 4.0F);
    const float gain = 1.0F / (1.0F + floor / peak * metal::powr(1.0F - peak, power));
    const float3 code = metal::clamp(pq_encoded(color, parameters.Signal) / ceiling, 0.0F, 1.0F);
    const float3 t = (code - start) / (1.0F - start);
    const float3 rolled = (2.0F * t * t * t - 3.0F * t * t + 1.0F) * start + (t * t * t - 2.0F * t * t + t) * (1.0F - start) + (3.0F * t * t - 2.0F * t * t * t) * peak;
    const float3 knee = metal::select(code, rolled, code > start);
    return pq_decoded(metal::clamp(gain * (knee + floor * metal::powr(1.0F - knee, power) - floor) + floor, floor, peak) * ceiling, parameters.Signal);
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

inline auto photoreceptor_contrast(const device PhotoreceptorParameters& parameters) -> float {
    const float mean = parameters.LogMean.read(uint2(0U)).x;
    const float highest = parameters.LogMaximum.read(uint2(0U)).x;
    const float lowest = parameters.LogMinimum.read(uint2(0U)).x;
    return highest <= lowest ? 1.0F : 0.3F + 0.7F * metal::powr((highest - mean) / (highest - lowest), 1.4F);
}

inline auto photoreceptor_applied(const float3 color, const device PhotoreceptorParameters& parameters) -> float3 {
    const float3 weights = float3(parameters.Luminance);
    const float3 mean = parameters.MeanColor.read(uint2(0U)).rgb;
    const float power = parameters.HasContrast != 0U ? parameters.Contrast : photoreceptor_contrast(parameters);
    const float3 global = metal::mix(float3(metal::dot(weights, mean)), mean, parameters.Chromatic);
    const float3 total =
        color + metal::powr(metal::exp(-parameters.Intensity) * metal::mix(global, metal::mix(float3(metal::dot(weights, color)), color, parameters.Chromatic), parameters.Light), power);
    return metal::select(color / total, float3(0.0F), total == 0.0F);
}

inline auto film_transmitted(const device FilmParameters& parameters, const float3 stimulus, const float density) -> float3 {
    const float2 range = float2(parameters.LogRange);
    const float2 toe = float2(parameters.Toe);
    const float2 shoulder = float2(parameters.Shoulder);
    const float3 exposure = metal::clamp((metal::log2(stimulus + metal::exp2(range.x)) - range.x) / (range.y - range.x), 0.0F, 1.0F);
    return metal::exp2(-density * segmented_curve(exposure, toe, (shoulder.y - toe.y) / (shoulder.x - toe.x), shoulder.x, 1.0F, 1.0F, 1.0F, 1.0F));
}

inline auto film_applied(const float3 color, const device FilmParameters& parameters) -> float3 {
    constexpr float unlifted = 1e-4F;
    const metal::float4x4 extension = transform(parameters.Extension);
    const float3 weights = float3(parameters.Weights) / (parameters.Weights.x + parameters.Weights.y + parameters.Weights.z);
    const float3 backlight = (extension * float4(float3(parameters.Backlight), 1.0F)).xyz * metal::exp2(parameters.PrintExposure);
    const float3 cap = film_transmitted(parameters, backlight * metal::exp2(-parameters.NegativeDensity), parameters.PrintDensity);
    const float black =
        metal::min(parameters.HasBlackPoint != 0U ? parameters.BlackPoint / 1000.0F : metal::dot(film_transmitted(parameters, backlight, parameters.PrintDensity) / cap, weights), 0.999F);
    const float3 negative = (extension * float4(color * float3(parameters.PreFilter) * metal::exp2(parameters.PreExposure), 1.0F)).xyz * metal::exp2(parameters.NegativeExposure);
    const float3 printed = film_transmitted(parameters, backlight * film_transmitted(parameters, negative, parameters.NegativeDensity), parameters.PrintDensity) / cap;
    const float mono = metal::dot(printed, weights);
    const float3 offset = mono < unlifted ? printed : printed * (metal::clamp((mono - black) / (1.0F - black), 0.0F, 1.0F) / mono);
    const float3 clipped = metal::clamp((transform(parameters.Back) * float4(offset, 1.0F)).xyz * float3(parameters.PostFilter), 0.0F, 1.0F);
    const float most = metal::max3(clipped.r, clipped.g, clipped.b);
    const float least = metal::min3(clipped.r, clipped.g, clipped.b);
    return metal::mix(clipped,
                      most - (most - clipped) * metal::fmin(parameters.MidtoneSaturation, most / (most - least)),
                      metal::max(1.0F - metal::abs(metal::dot(clipped, weights) - parameters.MidtoneWindow.x) / parameters.MidtoneWindow.y, 0.0F));
}
#endif
