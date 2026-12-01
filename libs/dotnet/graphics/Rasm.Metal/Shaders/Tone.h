#pragma once

#include <ShaderTypes.h>
#include <Transfers.h>

// --- [MODELS] --------------------------------------------------------------------------

typedef struct WhiteLevelTerms {
    float Value;
    TableTexture Statistic;
} WhiteLevelTerms;

typedef struct ToneCurveTerms {
    float PreserveHue;
} ToneCurveTerms;

typedef struct ToneCurveSigmoidTerms {
    ToneCurveTerms ToneCurve;
    float White;
    float Offset;
    float Exponent;
    float Skew;
    float MiddleGray;
} ToneCurveSigmoidTerms;

typedef struct ToneCurveSegmentedTerms {
    ToneCurveTerms ToneCurve;
    packed_float2 Toe;
    float Shoulder;
    float End;
    float Top;
    float Gamma;
    float White;
} ToneCurveSegmentedTerms;

typedef struct ToneCurveDragoTerms {
    ToneCurveTerms ToneCurve;
    float Bias;
    WhiteLevelTerms White;
    float Scale;
} ToneCurveDragoTerms;

typedef struct ToneCurveReinhardExtendedTerms {
    ToneCurveTerms ToneCurve;
    WhiteLevelTerms White;
} ToneCurveReinhardExtendedTerms;

typedef struct ToneCurveHableTerms {
    ToneCurveTerms ToneCurve;
    float A;
    float B;
    float C;
    float D;
    float E;
    float F;
    WhiteLevelTerms White;
} ToneCurveHableTerms;

typedef struct EetfTerms {
    float Source;
    float Peak;
    float Black;
    float KneeOffset;
    DynamicRangeTerms Signal;
} EetfTerms;

typedef struct PhotoreceptorTerms {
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
} PhotoreceptorTerms;

typedef struct FilmTerms {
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
} FilmTerms;

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto preserve_hue(const float3 input, const float3 mapped, const float preserve) -> float3 {
    const uint3 order = input.x >= input.y ? (input.y > input.z   ? uint3(2u, 1u, 0u)
                                              : input.z > input.x ? uint3(1u, 0u, 2u)
                                              : input.z > input.y ? uint3(1u, 2u, 0u)
                                                                  : uint3(2u, 1u, 0u))
                                           : (input.x >= input.z  ? uint3(2u, 0u, 1u)
                                              : input.z > input.y ? uint3(0u, 1u, 2u)
                                                                  : uint3(0u, 2u, 1u));
    const float chroma = input[order.z] - input[order.x];
    const float midscale = chroma != 0.0f ? (input[order.y] - input[order.x]) / chroma : 0.0f;
    const float naive = (1.0f - preserve) * mapped[order.y] + preserve * (mapped[order.x] + (mapped[order.z] - mapped[order.x]) * midscale);
    const float blend = input[order.x] + input[order.y] != 0.0f ? 2.0f * input[order.x] / (input[order.x] + input[order.y]) : 0.0f;
    const float target = blend * (mapped.x + mapped.y + mapped.z) + (1.0f - blend) * (mapped[order.x] + naive + mapped[order.z]);
    const bool lowered = naive <= mapped[order.y];
    const float corrected =
        lowered ? ((1.0f - preserve) * mapped[order.y] + preserve * (midscale * mapped[order.z] + (1.0f - midscale) * (target - mapped[order.z]))) / (1.0f + preserve * (1.0f - midscale))
                : ((1.0f - preserve) * mapped[order.y] + preserve * (mapped[order.x] * (1.0f - midscale) + midscale * (target - mapped[order.x]))) / (1.0f + preserve * midscale);
    const float3 placed = lowered ? float3(target - mapped[order.z] - corrected, corrected, mapped[order.z]) : float3(mapped[order.x], corrected, target - mapped[order.x] - corrected);
    const uint3 channels = uint3(0u, 1u, 2u);
    return metal::select(metal::select(float3(placed.z), float3(placed.y), channels == order.y), float3(placed.x), channels == order.x);
}

inline auto tone_curve_graded(const float3 input, const float3 mapped, const device ToneCurveTerms& terms) -> float3 {
    return terms.PreserveHue == 0.0f ? mapped : preserve_hue(input, mapped, terms.PreserveHue);
}

inline auto white_level(const device WhiteLevelTerms& level) -> float {
    const float white = metal::is_null_texture(level.Statistic) ? level.Value : level.Statistic.read(uint2(0u)).x;
    return white > 0.0f ? white : 1.0f;
}

template <typename T>
inline auto log1p_compensated(const T x) -> T {
    const T shifted = 1.0f + x;
    return metal::select(metal::log(shifted) * (x / (shifted - 1.0f)), x, shifted == 1.0f);
}

inline auto segmented_raw(const float x, const float2 toe, const float slope, const float shoulder, const float end, const float top, const float gamma) -> float {
    const float knee = toe.y + slope * (shoulder - toe.x);
    const float ceiling = metal::powr(top, gamma);
    const float bent = metal::powr(knee, gamma);
    return x < toe.x      ? metal::powr(toe.y, gamma) * metal::powr(x / toe.x, gamma * slope * toe.x / toe.y)
           : x < shoulder ? metal::powr(toe.y + slope * (x - toe.x), gamma)
           : x < end      ? ceiling - (ceiling - bent) * metal::powr((end - x) / (end - shoulder), gamma * slope * metal::powr(knee, gamma - 1.0f) * (end - shoulder) / (ceiling - bent))
                          : ceiling;
}

inline auto segmented_curve(const float3 x, const float2 toe, const float slope, const float shoulder, const float end, const float top, const float gamma, const float white) -> float3 {
    const float3 bounded = metal::max(x, 0.0f);
    return float3(segmented_raw(bounded.r, toe, slope, shoulder, end, top, gamma),
                  segmented_raw(bounded.g, toe, slope, shoulder, end, top, gamma),
                  segmented_raw(bounded.b, toe, slope, shoulder, end, top, gamma))
           / segmented_raw(white, toe, slope, shoulder, end, top, gamma);
}

inline auto tone_curve_sigmoid_applied(const float3 color, const device ToneCurveSigmoidTerms& terms) -> float3 {
    const float ceiling = metal::log(terms.MiddleGray / terms.White) / terms.Skew;
    const float3 film = terms.Exponent > 0.0f ? terms.Exponent * metal::log((terms.Offset + metal::max(color, 0.0f)) / (terms.Offset + terms.MiddleGray)) : float3(0.0f);
    const float3 paper = metal::log(1.0f - metal::exp(ceiling)) - film;
    const float3 mapped = metal::min(terms.White, terms.MiddleGray * metal::exp(-terms.Skew * (metal::max(ceiling, paper) + metal::log(1.0f + metal::exp(-metal::abs(ceiling - paper))))));
    return tone_curve_graded(color, mapped, terms.ToneCurve);
}

inline auto tone_curve_segmented_applied(const float3 color, const device ToneCurveSegmentedTerms& terms) -> float3 {
    return tone_curve_graded(color, segmented_curve(color, float2(terms.Toe), 1.0f, terms.Shoulder, terms.End, terms.Top, terms.Gamma, terms.White), terms.ToneCurve);
}

inline auto tone_curve_drago_applied(const float3 color, const device ToneCurveDragoTerms& terms) -> float3 {
    const float white = white_level(terms.White);
    const float3 light = metal::max(color, 0.0f);
    const float3 mapped =
        terms.Scale * log1p_compensated(light) / (log1p_compensated(white) / M_LN10_F * metal::log(2.0f + 8.0f * metal::powr(light / white, metal::log(terms.Bias) / metal::log(0.5f))));
    return tone_curve_graded(color, mapped, terms.ToneCurve);
}

inline auto tone_curve_reinhard_applied(const float3 color, const device ToneCurveTerms& terms) -> float3 { return tone_curve_graded(color, color / (1.0f + color), terms); }

inline auto tone_curve_reinhard_extended_applied(const float3 color, const device ToneCurveReinhardExtendedTerms& terms) -> float3 {
    const float white = white_level(terms.White);
    return tone_curve_graded(color, color * (1.0f + color / (white * white)) / (1.0f + color), terms.ToneCurve);
}

template <typename T>
inline auto hable_raw(const device ToneCurveHableTerms& terms, const T x) -> T {
    return (x * (terms.A * x + terms.C * terms.B) + terms.D * terms.E) / (x * (terms.A * x + terms.B) + terms.D * terms.F) - terms.E / terms.F;
}

inline auto tone_curve_hable_applied(const float3 color, const device ToneCurveHableTerms& terms) -> float3 {
    const float normalizer = hable_raw(terms, white_level(terms.White));
    return tone_curve_graded(color, hable_raw(terms, color) / (normalizer != 0.0f ? normalizer : 1.0f), terms.ToneCurve);
}

inline auto eetf_applied(const float3 color, const device EetfTerms& terms) -> float3 {
    const float fitted = metal::min(terms.Peak, terms.Source) / terms.Signal.White;
    const float3 levels = pq_encoded(float3(terms.Source / terms.Signal.White, fitted, terms.Black * fitted), terms.Signal);
    const float ceiling = levels.x;
    const float peak = levels.y / levels.x;
    const float floor = levels.z / levels.x;
    const float start = (1.0f + terms.KneeOffset) * peak - terms.KneeOffset;
    const float power = metal::min(1.0f / floor, 4.0f);
    const float gain = 1.0f / (1.0f + floor / peak * metal::powr(1.0f - peak, power));
    const float3 code = metal::clamp(pq_encoded(color, terms.Signal) / ceiling, 0.0f, 1.0f);
    const float3 t = (code - start) / (1.0f - start);
    const float3 rolled = (2.0f * t * t * t - 3.0f * t * t + 1.0f) * start + (t * t * t - 2.0f * t * t + t) * (1.0f - start) + (3.0f * t * t - 2.0f * t * t * t) * peak;
    const float3 knee = metal::select(code, rolled, code > start);
    return pq_decoded(metal::clamp(gain * (knee + floor * metal::powr(1.0f - knee, power) - floor) + floor, floor, peak) * ceiling, terms.Signal);
}

inline auto negative_desaturation_applied(const float3 color) -> float3 {
    const float average = metal::max((color.r + color.g + color.b) / 3.0f, 0.0f);
    const float least = metal::min3(color.r, color.g, color.b);
    return metal::mix(color, float3(average), least < 0.0f ? -least / (average - least) : 0.0f);
}

inline auto pbr_neutral_applied(const float3 color) -> float3 {
    constexpr float fresnel = 0.04f;
    constexpr float specular = 0.8f - fresnel;
    constexpr float desaturation = 0.15f;
    const float least = metal::min3(color.r, color.g, color.b);
    const float3 shifted = color - (least < 2.0f * fresnel ? least - least * least / (4.0f * fresnel) : fresnel);
    const float peak = metal::max3(shifted.r, shifted.g, shifted.b);
    const float compressed = 1.0f - (1.0f - specular) * (1.0f - specular) / (peak + (1.0f - specular) - specular);
    return peak < specular ? shifted : metal::mix(shifted * (compressed / peak), float3(compressed), 1.0f - 1.0f / (desaturation * (peak - compressed) + 1.0f));
}

inline auto photoreceptor_contrast(const device PhotoreceptorTerms& terms) -> float {
    const float mean = terms.LogMean.read(uint2(0u)).x;
    const float highest = terms.LogMaximum.read(uint2(0u)).x;
    const float lowest = terms.LogMinimum.read(uint2(0u)).x;
    return highest == lowest ? 1.0f : 0.3f + 0.7f * metal::powr((highest - mean) / (highest - lowest), 1.4f);
}

inline auto photoreceptor_applied(const float3 color, const device PhotoreceptorTerms& terms) -> float3 {
    const float3 weights = float3(terms.Luminance);
    const float3 mean = terms.MeanColor.read(uint2(0u)).rgb;
    const float power = terms.HasContrast != 0u ? terms.Contrast : photoreceptor_contrast(terms);
    const float3 global = metal::mix(float3(metal::dot(weights, mean)), mean, terms.Chromatic);
    const float3 total = color + metal::powr(metal::exp(-terms.Intensity) * metal::mix(global, metal::mix(float3(metal::dot(weights, color)), color, terms.Chromatic), terms.Light), power);
    return metal::select(color / total, float3(0.0f), total == 0.0f);
}

inline auto film_transmitted(const device FilmTerms& terms, const float3 stimulus, const float density) -> float3 {
    const float2 range = float2(terms.LogRange);
    const float2 toe = float2(terms.Toe);
    const float2 shoulder = float2(terms.Shoulder);
    const float3 exposure = metal::clamp((metal::log2(stimulus + metal::exp2(range.x)) - range.x) / (range.y - range.x), 0.0f, 1.0f);
    return metal::exp2(-density * segmented_curve(exposure, toe, (shoulder.y - toe.y) / (shoulder.x - toe.x), shoulder.x, 1.0f, 1.0f, 1.0f, 1.0f));
}

inline auto film_applied(const float3 color, const device FilmTerms& terms) -> float3 {
    constexpr float unlifted = 1e-4f;
    const metal::float4x4 extension = transform(terms.Extension);
    const float3 weights = float3(terms.Weights) / (terms.Weights.x + terms.Weights.y + terms.Weights.z);
    const float3 backlight = (extension * float4(float3(terms.Backlight), 1.0f)).xyz * metal::exp2(terms.PrintExposure);
    const float3 cap = film_transmitted(terms, backlight * metal::exp2(-terms.NegativeDensity), terms.PrintDensity);
    const float black = metal::min(terms.HasBlackPoint != 0u ? terms.BlackPoint / 1000.0f : metal::dot(film_transmitted(terms, backlight, terms.PrintDensity) / cap, weights), 0.999f);
    const float3 negative = (extension * float4(color * float3(terms.PreFilter) * metal::exp2(terms.PreExposure), 1.0f)).xyz * metal::exp2(terms.NegativeExposure);
    const float3 printed = film_transmitted(terms, backlight * film_transmitted(terms, negative, terms.NegativeDensity), terms.PrintDensity) / cap;
    const float mono = metal::dot(printed, weights);
    const float3 offset = mono < unlifted ? printed : printed * (metal::clamp((mono - black) / (1.0f - black), 0.0f, 1.0f) / mono);
    const float3 clipped = metal::clamp((transform(terms.Back) * float4(offset, 1.0f)).xyz * float3(terms.PostFilter), 0.0f, 1.0f);
    const float most = metal::max3(clipped.r, clipped.g, clipped.b);
    const float least = metal::min3(clipped.r, clipped.g, clipped.b);
    return metal::mix(clipped,
                      most - (most - clipped) * metal::fmin(terms.MidtoneSaturation, most / (most - least)),
                      metal::max(1.0f - metal::abs(metal::dot(clipped, weights) - terms.MidtoneWindow.x) / terms.MidtoneWindow.y, 0.0f));
}
#endif
