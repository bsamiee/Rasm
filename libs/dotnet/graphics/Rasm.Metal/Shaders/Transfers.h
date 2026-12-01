#pragma once

#include <ShaderTypes.h>

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum LowerSegmentCode {
    LowerSegmentCodeLogarithmic,
    LowerSegmentCodePower,
} LowerSegmentCode;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct LogCurveTerms {
    float Base;
    packed_float3 LogSideSlope;
    packed_float3 LogSideOffset;
    packed_float3 LinSideSlope;
    packed_float3 LinSideOffset;
    uint32_t HasCamera;
    packed_float3 LinSideBreak;
    packed_float3 LinearSlope;
} LogCurveTerms;

typedef struct DynamicRangeTerms {
    float White;
    float Peak;
} DynamicRangeTerms;

typedef struct LogTerms {
    LogCurveTerms Curve;
    uint32_t Inverted;
} LogTerms;

typedef struct ExponentTerms {
    uint32_t MonCurve;
    uint32_t Mirror;
    uint32_t PassThru;
    uint32_t Forward;
    packed_float3 Power;
    packed_float3 Offset;
} ExponentTerms;

typedef struct TransferTerms {
    uint32_t Inverted;
} TransferTerms;

typedef struct TransferGammaTerms {
    TransferTerms Transfer;
    float Exponent;
    float Offset;
} TransferGammaTerms;

typedef struct TransferPqTerms {
    TransferTerms Transfer;
    DynamicRangeTerms Range;
} TransferPqTerms;

typedef struct TransferHlgTerms {
    TransferTerms Transfer;
    DynamicRangeTerms Range;
    packed_float3 Luminance;
} TransferHlgTerms;

typedef struct TransferLogTerms {
    TransferTerms Transfer;
    LogCurveTerms Curve;
    uint32_t HasLower;
    LowerSegmentCode Lower;
    float Joint;
    LogCurveTerms Below;
    float Scale;
    float Shift;
    float Exponent;
} TransferLogTerms;

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto log_curve_logarithmic(const device LogCurveTerms& curve, const float3 linear) -> float3 {
    return float3(curve.LogSideSlope) * (metal::log2(metal::max(float3(curve.LinSideSlope) * linear + float3(curve.LinSideOffset), metal::numeric_limits<float>::min())) / metal::log2(curve.Base))
           + float3(curve.LogSideOffset);
}

inline auto log_curve_exponential(const device LogCurveTerms& curve, const float3 encoded) -> float3 {
    return (metal::exp2((encoded - float3(curve.LogSideOffset)) / float3(curve.LogSideSlope) * metal::log2(curve.Base)) - float3(curve.LinSideOffset)) / float3(curve.LinSideSlope);
}

inline auto log_curve_forward(const device LogCurveTerms& curve, const float3 linear) -> float3 {
    return curve.HasCamera != 0u ? metal::select(log_curve_logarithmic(curve, linear),
                                                 float3(curve.LinearSlope) * (linear - float3(curve.LinSideBreak)) + log_curve_logarithmic(curve, float3(curve.LinSideBreak)),
                                                 linear <= float3(curve.LinSideBreak))
                                 : log_curve_logarithmic(curve, linear);
}

inline auto log_curve_inverse(const device LogCurveTerms& curve, const float3 encoded) -> float3 {
    const float3 joint = log_curve_logarithmic(curve, float3(curve.LinSideBreak));
    return curve.HasCamera != 0u ? metal::select(log_curve_exponential(curve, encoded), (encoded - joint) / float3(curve.LinearSlope) + float3(curve.LinSideBreak), encoded <= joint)
                                 : log_curve_exponential(curve, encoded);
}

inline auto log_applied(const float3 color, const device LogTerms& terms) -> float3 { return terms.Inverted != 0u ? log_curve_inverse(terms.Curve, color) : log_curve_forward(terms.Curve, color); }

inline auto exponent_curve(const float3 x, const float3 power, const float3 offset, const bool mon_curve, const bool mirror, const bool pass_thru, const bool forward) -> float3 {
    const float3 knee = offset / (power - 1.0f);
    const float3 slope = metal::powr(knee * power / (1.0f + offset), power) / knee;
    const float3 exponent = forward ? power : 1.0f / power;
    const float3 magnitude = mirror || pass_thru ? metal::abs(x) : mon_curve ? x : metal::max(x, 0.0f);
    const float3 basic = metal::powr(metal::max(magnitude, 0.0f), exponent);
    const float3 joined = forward ? metal::select(magnitude * slope, metal::powr((magnitude + offset) / (1.0f + offset), power), magnitude >= knee)
                                  : metal::select(magnitude / slope, (1.0f + offset) * metal::powr(magnitude, exponent) - offset, magnitude >= knee * slope);
    const float3 y = mon_curve ? metal::select(basic, joined, offset > 0.0f) : basic;
    return mirror ? metal::copysign(y, x) : pass_thru ? metal::select(y, x, x < 0.0f) : y;
}

inline auto exponent_applied(const float3 color, const device ExponentTerms& terms) -> float3 {
    return exponent_curve(color, float3(terms.Power), float3(terms.Offset), terms.MonCurve != 0u, terms.Mirror != 0u, terms.PassThru != 0u, terms.Forward != 0u);
}

inline auto transfer_gamma_applied(const float3 color, const device TransferGammaTerms& terms) -> float3 {
    return exponent_curve(color, float3(terms.Exponent), float3(terms.Offset), terms.Offset > 0.0f, false, false, terms.Transfer.Inverted != 0u);
}

inline auto st2084_encode(const float3 value) -> float3 {
    constexpr float m1 = 2610.0f / 16384.0f;
    constexpr float m2 = 2523.0f / 4096.0f * 128.0f;
    constexpr float c1 = 3424.0f / 4096.0f;
    constexpr float c2 = 2413.0f / 4096.0f * 32.0f;
    constexpr float c3 = 2392.0f / 4096.0f * 32.0f;
    const float3 response = metal::powr(metal::max(value, 0.0f), m1);
    return metal::powr((c1 + c2 * response) / (1.0f + c3 * response), m2);
}

inline auto st2084_decode(const float3 code) -> float3 {
    constexpr float m1 = 2610.0f / 16384.0f;
    constexpr float m2 = 2523.0f / 4096.0f * 128.0f;
    constexpr float c1 = 3424.0f / 4096.0f;
    constexpr float c2 = 2413.0f / 4096.0f * 32.0f;
    constexpr float c3 = 2392.0f / 4096.0f * 32.0f;
    const float3 response = metal::powr(metal::max(code, 0.0f), 1.0f / m2);
    return metal::powr(metal::max(response - c1, 0.0f) / (c2 - c3 * response), 1.0f / m1);
}

inline auto pq_encoded(const float3 light, const device DynamicRangeTerms& range) -> float3 {
    constexpr float peak = 10000.0f;
    return st2084_encode(light * (range.White / peak));
}

inline auto pq_decoded(const float3 code, const device DynamicRangeTerms& range) -> float3 {
    constexpr float peak = 10000.0f;
    return st2084_decode(code) * (peak / range.White);
}

inline auto transfer_pq_applied(const float3 color, const device TransferPqTerms& terms) -> float3 {
    return terms.Transfer.Inverted != 0u ? pq_decoded(color, terms.Range) : pq_encoded(color, terms.Range);
}

inline auto hlg_oetf(const float3 light) -> float3 {
    constexpr float a = 0.17883277f;
    constexpr float b = 0.28466892f;
    constexpr float c = 0.55991073f;
    const float3 bounded = metal::max(light, 0.0f);
    return metal::select(a * metal::log(12.0f * bounded - b) + c, metal::sqrt(3.0f * bounded), bounded <= 1.0f / 12.0f);
}

inline auto hlg_inverse_oetf(const float3 code) -> float3 {
    constexpr float a = 0.17883277f;
    constexpr float b = 0.28466892f;
    constexpr float c = 0.55991073f;
    return metal::select((metal::exp((code - c) / a) + b) / 12.0f, code * code / 3.0f, code <= 0.5f);
}

inline auto transfer_hlg_applied(const float3 color, const device TransferHlgTerms& terms) -> float3 {
    constexpr float black = 1e-4f;
    const float gamma = 1.2f + 0.42f * metal::log10(terms.Range.Peak / 1000.0f);
    const float scale = terms.Range.White / terms.Range.Peak;
    const float3 weights = float3(terms.Luminance);
    const float3 scene = hlg_inverse_oetf(color);
    return terms.Transfer.Inverted != 0u ? scene * (metal::powr(metal::max(metal::dot(scene, weights), metal::powr(black, 1.0f / gamma) / 3.0f), gamma - 1.0f) / scale)
                                         : hlg_oetf(color * scale * metal::powr(metal::max(metal::dot(color, weights) * scale, black / metal::powr(3.0f, gamma)), (1.0f - gamma) / gamma));
}

inline auto transfer_aces_cc_applied(const float3 color, const device TransferTerms& terms) -> float3 {
    constexpr float lower = (9.72f - 15.0f) / 17.52f;
    const float upper = (metal::log2(float(metal::numeric_limits<half>::max())) + 9.72f) / 17.52f;
    const float3 raised = metal::exp2(color * 17.52f - 9.72f);
    return terms.Inverted != 0u
               ? metal::select(metal::select(metal::select(float3(float(metal::numeric_limits<half>::max())), raised, color < upper), (raised - metal::exp2(-16.0f)) * 2.0f, color <= lower),
                               color,
                               metal::isnan(color))
               : metal::select(metal::select((metal::log2(color) + 9.72f) / 17.52f, (metal::log2(metal::exp2(-16.0f) + color * 0.5f) + 9.72f) / 17.52f, color < metal::exp2(-15.0f)),
                               float3((-16.0f + 9.72f) / 17.52f),
                               color <= 0.0f);
}

inline auto lower_segment_encode(const device TransferLogTerms& terms, const float3 linear) -> float3 {
    switch (terms.Lower) {
    case LowerSegmentCodeLogarithmic:
        return log_curve_forward(terms.Below, linear);
    case LowerSegmentCodePower:
        return terms.Scale * metal::powr(metal::max(linear + terms.Shift, 0.0f), terms.Exponent);
    }
}

inline auto lower_segment_decode(const device TransferLogTerms& terms, const float3 code) -> float3 {
    switch (terms.Lower) {
    case LowerSegmentCodeLogarithmic:
        return log_curve_inverse(terms.Below, code);
    case LowerSegmentCodePower:
        return metal::powr(metal::max(code / terms.Scale, 0.0f), 1.0f / terms.Exponent) - terms.Shift;
    }
}

inline auto transfer_log_applied(const float3 color, const device TransferLogTerms& terms) -> float3 {
    const float3 upper = terms.Transfer.Inverted != 0u ? log_curve_inverse(terms.Curve, color) : log_curve_forward(terms.Curve, color);
    return terms.HasLower == 0u            ? upper
           : terms.Transfer.Inverted != 0u ? metal::select(upper, lower_segment_decode(terms, color), color < log_curve_forward(terms.Curve, float3(terms.Joint)))
                                           : metal::select(upper, lower_segment_encode(terms, color), color < terms.Joint);
}
#endif
