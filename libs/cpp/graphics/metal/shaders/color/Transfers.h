#pragma once

#include "metal/shaders/shared/shader_types.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum LowerSegmentCode {
    LowerSegmentCodeLogarithmic,
    LowerSegmentCodePower,
} LowerSegmentCode;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct LogCurveParameters {
    float Base;
    packed_float3 LogSideSlope;
    packed_float3 LogSideOffset;
    packed_float3 LinSideSlope;
    packed_float3 LinSideOffset;
    uint32_t HasCamera;
    packed_float3 LinSideBreak;
    packed_float3 LinearSlope;
} LogCurveParameters;

typedef struct DynamicRangeParameters {
    float White;
    float Peak;
} DynamicRangeParameters;

typedef struct LogParameters {
    LogCurveParameters Curve;
    uint32_t Inverted;
} LogParameters;

typedef struct ExponentParameters {
    uint32_t MonCurve;
    uint32_t Mirror;
    uint32_t PassThru;
    uint32_t Forward;
    packed_float3 Power;
    packed_float3 Offset;
} ExponentParameters;

typedef struct TransferParameters {
    uint32_t Inverted;
} TransferParameters;

typedef struct TransferGammaParameters {
    TransferParameters Transfer;
    float Exponent;
    float Offset;
} TransferGammaParameters;

typedef struct TransferPqParameters {
    TransferParameters Transfer;
    DynamicRangeParameters Range;
} TransferPqParameters;

typedef struct TransferHlgParameters {
    TransferParameters Transfer;
    DynamicRangeParameters Range;
    packed_float3 Luminance;
} TransferHlgParameters;

typedef struct TransferLogParameters {
    TransferParameters Transfer;
    LogCurveParameters Curve;
    uint32_t HasLower;
    LowerSegmentCode Lower;
    float Joint;
    LogCurveParameters Below;
    float Scale;
    float Shift;
    float Exponent;
} TransferLogParameters;

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto log_curve_logarithmic(const device LogCurveParameters& curve, const float3 linear) -> float3 {
    return float3(curve.LogSideSlope) * (metal::log2(metal::max(float3(curve.LinSideSlope) * linear + float3(curve.LinSideOffset), metal::numeric_limits<float>::min())) / metal::log2(curve.Base))
           + float3(curve.LogSideOffset);
}

inline auto log_curve_exponential(const device LogCurveParameters& curve, const float3 encoded) -> float3 {
    return (metal::exp2((encoded - float3(curve.LogSideOffset)) / float3(curve.LogSideSlope) * metal::log2(curve.Base)) - float3(curve.LinSideOffset)) / float3(curve.LinSideSlope);
}

inline auto log_curve_forward(const device LogCurveParameters& curve, const float3 linear) -> float3 {
    return curve.HasCamera != 0U ? metal::select(log_curve_logarithmic(curve, linear),
                                                 float3(curve.LinearSlope) * (linear - float3(curve.LinSideBreak)) + log_curve_logarithmic(curve, float3(curve.LinSideBreak)),
                                                 linear <= float3(curve.LinSideBreak))
                                 : log_curve_logarithmic(curve, linear);
}

inline auto log_curve_inverse(const device LogCurveParameters& curve, const float3 encoded) -> float3 {
    const float3 linear = log_curve_exponential(curve, encoded);
    if (curve.HasCamera == 0U) {
        return linear;
    }
    const float3 joint = log_curve_logarithmic(curve, float3(curve.LinSideBreak));
    return metal::select(linear, (encoded - joint) / float3(curve.LinearSlope) + float3(curve.LinSideBreak), encoded <= joint);
}

inline auto log_applied(const float3 color, const device LogParameters& parameters) -> float3 {
    return parameters.Inverted != 0U ? log_curve_inverse(parameters.Curve, color) : log_curve_forward(parameters.Curve, color);
}

inline auto exponent_curve(const float3 x, const float3 power, const float3 offset, const bool mon_curve, const bool mirror, const bool pass_thru, const bool forward) -> float3 {
    const float3 exponent = forward ? power : 1.0F / power;
    const float3 magnitude = mirror || pass_thru ? metal::abs(x) : x;
    const float3 bounded = metal::max(magnitude, 0.0F);
    float3 y;
    if (mon_curve) {
        const float3 spread = 1.0F + offset;
        const float3 knee = offset / (power - 1.0F);
        const float3 slope = metal::powr(knee * power / spread, power) / knee;
        const bool3 has_toe = offset > 0.0F;
        const bool3 upper = has_toe && magnitude >= (forward ? knee : knee * slope);
        const float3 base = metal::select(bounded, forward ? (magnitude + offset) / spread : magnitude, upper);
        const float3 raised = metal::powr(base, exponent);
        const float3 curved = forward ? raised : metal::select(raised, spread * raised - offset, upper);
        y = metal::select(curved, forward ? magnitude * slope : magnitude / slope, has_toe && !upper);
    } else {
        y = metal::powr(bounded, exponent);
    }
    return mirror ? metal::copysign(y, x) : pass_thru ? metal::select(y, x, x < 0.0F) : y;
}

inline auto exponent_applied(const float3 color, const device ExponentParameters& parameters) -> float3 {
    return exponent_curve(color, float3(parameters.Power), float3(parameters.Offset), parameters.MonCurve != 0U, parameters.Mirror != 0U, parameters.PassThru != 0U, parameters.Forward != 0U);
}

inline auto transfer_gamma_applied(const float3 color, const device TransferGammaParameters& parameters) -> float3 {
    return exponent_curve(color, float3(parameters.Exponent), float3(parameters.Offset), parameters.Offset > 0.0F, false, false, parameters.Transfer.Inverted != 0U);
}

inline auto st2084_encode(const float3 value) -> float3 {
    constexpr float m1 = 2610.0F / 16384.0F;
    constexpr float m2 = 2523.0F / 4096.0F * 128.0F;
    constexpr float c1 = 3424.0F / 4096.0F;
    constexpr float c2 = 2413.0F / 4096.0F * 32.0F;
    constexpr float c3 = 2392.0F / 4096.0F * 32.0F;
    const float3 response = metal::powr(metal::max(value, 0.0F), m1);
    return metal::powr((c1 + c2 * response) / (1.0F + c3 * response), m2);
}

inline auto st2084_decode(const float3 code) -> float3 {
    constexpr float m1 = 2610.0F / 16384.0F;
    constexpr float m2 = 2523.0F / 4096.0F * 128.0F;
    constexpr float c1 = 3424.0F / 4096.0F;
    constexpr float c2 = 2413.0F / 4096.0F * 32.0F;
    constexpr float c3 = 2392.0F / 4096.0F * 32.0F;
    const float3 response = metal::powr(metal::max(code, 0.0F), 1.0F / m2);
    return metal::powr(metal::max(response - c1, 0.0F) / (c2 - c3 * response), 1.0F / m1);
}

inline auto pq_encoded(const float3 light, const device DynamicRangeParameters& range) -> float3 {
    constexpr float peak = 10000.0F;
    return st2084_encode(light * (range.White / peak));
}

inline auto pq_decoded(const float3 code, const device DynamicRangeParameters& range) -> float3 {
    constexpr float peak = 10000.0F;
    return st2084_decode(code) * (peak / range.White);
}

inline auto transfer_pq_applied(const float3 color, const device TransferPqParameters& parameters) -> float3 {
    return parameters.Transfer.Inverted != 0U ? pq_decoded(color, parameters.Range) : pq_encoded(color, parameters.Range);
}

inline auto hlg_oetf(const float3 light) -> float3 {
    constexpr float a = 0.17883277F;
    constexpr float b = 0.28466892F;
    constexpr float c = 0.55991073F;
    const float3 bounded = metal::max(light, 0.0F);
    return metal::select(a * metal::log(12.0F * bounded - b) + c, metal::sqrt(3.0F * bounded), bounded <= 1.0F / 12.0F);
}

inline auto hlg_inverse_oetf(const float3 code) -> float3 {
    constexpr float a = 0.17883277F;
    constexpr float b = 0.28466892F;
    constexpr float c = 0.55991073F;
    return metal::select((metal::exp((code - c) / a) + b) / 12.0F, code * code / 3.0F, code <= 0.5F);
}

inline auto transfer_hlg_applied(const float3 color, const device TransferHlgParameters& parameters) -> float3 {
    constexpr float black = 1e-4F;
    const float gamma = 1.2F + 0.42F * metal::log10(parameters.Range.Peak / 1000.0F);
    const float scale = parameters.Range.White / parameters.Range.Peak;
    const float3 weights = float3(parameters.Luminance);
    if (parameters.Transfer.Inverted != 0U) {
        const float3 scene = hlg_inverse_oetf(color);
        return scene * (metal::powr(metal::max(metal::dot(scene, weights), metal::powr(black, 1.0F / gamma) / 3.0F), gamma - 1.0F) / scale);
    }
    return hlg_oetf(color * scale * metal::powr(metal::max(metal::dot(color, weights) * scale, black / metal::powr(3.0F, gamma)), (1.0F - gamma) / gamma));
}

inline auto transfer_aces_cc_applied(const float3 color, const device TransferParameters& parameters) -> float3 {
    constexpr float toe = 0x1p-16F;
    if (parameters.Inverted != 0U) {
        constexpr float lower = (9.72F - 15.0F) / 17.52F;
        constexpr float maximum = float(metal::numeric_limits<half>::max());
        const float upper = (metal::log2(maximum) + 9.72F) / 17.52F;
        const float3 raised = metal::exp2(color * 17.52F - 9.72F);
        const float3 linear = metal::select(metal::select(float3(maximum), raised, color < upper), (raised - toe) * 2.0F, color <= lower);
        return metal::select(linear, color, metal::isnan(color));
    }
    const float3 light = metal::select(color, toe + color * 0.5F, color < 2.0F * toe);
    return metal::select((metal::log2(light) + 9.72F) / 17.52F, float3((-16.0F + 9.72F) / 17.52F), color <= 0.0F);
}

inline auto lower_segment_encode(const device TransferLogParameters& parameters, const float3 linear) -> float3 {
    switch (parameters.Lower) {
    case LowerSegmentCodeLogarithmic:
        return log_curve_forward(parameters.Below, linear);
    case LowerSegmentCodePower:
        return parameters.Scale * metal::powr(metal::max(linear + parameters.Shift, 0.0F), parameters.Exponent);
    }
}

inline auto lower_segment_decode(const device TransferLogParameters& parameters, const float3 code) -> float3 {
    switch (parameters.Lower) {
    case LowerSegmentCodeLogarithmic:
        return log_curve_inverse(parameters.Below, code);
    case LowerSegmentCodePower:
        return metal::powr(metal::max(code / parameters.Scale, 0.0F), 1.0F / parameters.Exponent) - parameters.Shift;
    }
}

inline auto transfer_log_applied(const float3 color, const device TransferLogParameters& parameters) -> float3 {
    const float3 upper = parameters.Transfer.Inverted != 0U ? log_curve_inverse(parameters.Curve, color) : log_curve_forward(parameters.Curve, color);
    return parameters.HasLower == 0U            ? upper
           : parameters.Transfer.Inverted != 0U ? metal::select(upper, lower_segment_decode(parameters, color), color < log_curve_forward(parameters.Curve, float3(parameters.Joint)))
                                                : metal::select(upper, lower_segment_encode(parameters, color), color < parameters.Joint);
}
#endif
