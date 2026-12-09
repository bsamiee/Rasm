#pragma once

#include "metal/shaders/shared/shader_types.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Lower_segment_code {
    lower_segment_code_logarithmic,
    lower_segment_code_power,
} Lower_segment_code;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Log_curve_parameters {
    float base;
    packed_float3 log_side_slope;
    packed_float3 log_side_offset;
    packed_float3 lin_side_slope;
    packed_float3 lin_side_offset;
    uint32_t has_camera;
    packed_float3 lin_side_break;
    packed_float3 linear_slope;
} Log_curve_parameters;

typedef struct Dynamic_range_parameters {
    float white;
    float peak;
} Dynamic_range_parameters;

typedef struct Log_parameters {
    Log_curve_parameters curve;
    uint32_t inverted;
} Log_parameters;

typedef struct Exponent_parameters {
    uint32_t mon_curve;
    uint32_t mirror;
    uint32_t pass_thru;
    uint32_t forward;
    packed_float3 power;
    packed_float3 offset;
} Exponent_parameters;

typedef struct Transfer_parameters {
    uint32_t inverted;
} Transfer_parameters;

typedef struct Transfer_gamma_parameters {
    Transfer_parameters transfer;
    float exponent;
    float offset;
} Transfer_gamma_parameters;

typedef struct Transfer_pq_parameters {
    Transfer_parameters transfer;
    Dynamic_range_parameters range;
} Transfer_pq_parameters;

typedef struct Transfer_hlg_parameters {
    Transfer_parameters transfer;
    Dynamic_range_parameters range;
    packed_float3 luminance;
} Transfer_hlg_parameters;

typedef struct Transfer_log_parameters {
    Transfer_parameters transfer;
    Log_curve_parameters curve;
    uint32_t has_lower;
    Lower_segment_code lower;
    float joint;
    Log_curve_parameters below;
    float scale;
    float shift;
    float exponent;
} Transfer_log_parameters;

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto log_curve_logarithmic(const device Log_curve_parameters& curve, const float3 linear) -> float3 {
    return float3(curve.log_side_slope)
               * (metal::log2(metal::max(float3(curve.lin_side_slope) * linear + float3(curve.lin_side_offset), metal::numeric_limits<float>::min())) / metal::log2(curve.base))
           + float3(curve.log_side_offset);
}

inline auto log_curve_exponential(const device Log_curve_parameters& curve, const float3 encoded) -> float3 {
    return (metal::exp2((encoded - float3(curve.log_side_offset)) / float3(curve.log_side_slope) * metal::log2(curve.base)) - float3(curve.lin_side_offset)) / float3(curve.lin_side_slope);
}

inline auto log_curve_forward(const device Log_curve_parameters& curve, const float3 linear) -> float3 {
    return curve.has_camera != 0U ? metal::select(log_curve_logarithmic(curve, linear),
                                                  float3(curve.linear_slope) * (linear - float3(curve.lin_side_break)) + log_curve_logarithmic(curve, float3(curve.lin_side_break)),
                                                  linear <= float3(curve.lin_side_break))
                                  : log_curve_logarithmic(curve, linear);
}

inline auto log_curve_inverse(const device Log_curve_parameters& curve, const float3 encoded) -> float3 {
    const float3 linear = log_curve_exponential(curve, encoded);
    if (curve.has_camera == 0U) {
        return linear;
    }
    const float3 joint = log_curve_logarithmic(curve, float3(curve.lin_side_break));
    return metal::select(linear, (encoded - joint) / float3(curve.linear_slope) + float3(curve.lin_side_break), encoded <= joint);
}

inline auto log_applied(const float3 color, const device Log_parameters& parameters) -> float3 {
    return parameters.inverted != 0U ? log_curve_inverse(parameters.curve, color) : log_curve_forward(parameters.curve, color);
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

inline auto exponent_applied(const float3 color, const device Exponent_parameters& parameters) -> float3 {
    return exponent_curve(color, float3(parameters.power), float3(parameters.offset), parameters.mon_curve != 0U, parameters.mirror != 0U, parameters.pass_thru != 0U, parameters.forward != 0U);
}

inline auto transfer_gamma_applied(const float3 color, const device Transfer_gamma_parameters& parameters) -> float3 {
    return exponent_curve(color, float3(parameters.exponent), float3(parameters.offset), parameters.offset > 0.0F, false, false, parameters.transfer.inverted != 0U);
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

inline auto pq_encoded(const float3 light, const device Dynamic_range_parameters& range) -> float3 {
    constexpr float peak = 10000.0F;
    return st2084_encode(light * (range.white / peak));
}

inline auto pq_decoded(const float3 code, const device Dynamic_range_parameters& range) -> float3 {
    constexpr float peak = 10000.0F;
    return st2084_decode(code) * (peak / range.white);
}

inline auto transfer_pq_applied(const float3 color, const device Transfer_pq_parameters& parameters) -> float3 {
    return parameters.transfer.inverted != 0U ? pq_decoded(color, parameters.range) : pq_encoded(color, parameters.range);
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

inline auto transfer_hlg_applied(const float3 color, const device Transfer_hlg_parameters& parameters) -> float3 {
    constexpr float black = 1e-4F;
    const float gamma = 1.2F + 0.42F * metal::log10(parameters.range.peak / 1000.0F);
    const float scale = parameters.range.white / parameters.range.peak;
    const float3 weights = float3(parameters.luminance);
    if (parameters.transfer.inverted != 0U) {
        const float3 scene = hlg_inverse_oetf(color);
        return scene * (metal::powr(metal::max(metal::dot(scene, weights), metal::powr(black, 1.0F / gamma) / 3.0F), gamma - 1.0F) / scale);
    }
    return hlg_oetf(color * scale * metal::powr(metal::max(metal::dot(color, weights) * scale, black / metal::powr(3.0F, gamma)), (1.0F - gamma) / gamma));
}

inline auto transfer_aces_cc_applied(const float3 color, const device Transfer_parameters& parameters) -> float3 {
    constexpr float toe = 0x1p-16F;
    if (parameters.inverted != 0U) {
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

inline auto lower_segment_encode(const device Transfer_log_parameters& parameters, const float3 linear) -> float3 {
    switch (parameters.lower) {
    case lower_segment_code_logarithmic:
        return log_curve_forward(parameters.below, linear);
    case lower_segment_code_power:
        return parameters.scale * metal::powr(metal::max(linear + parameters.shift, 0.0F), parameters.exponent);
    }
}

inline auto lower_segment_decode(const device Transfer_log_parameters& parameters, const float3 code) -> float3 {
    switch (parameters.lower) {
    case lower_segment_code_logarithmic:
        return log_curve_inverse(parameters.below, code);
    case lower_segment_code_power:
        return metal::powr(metal::max(code / parameters.scale, 0.0F), 1.0F / parameters.exponent) - parameters.shift;
    }
}

inline auto transfer_log_applied(const float3 color, const device Transfer_log_parameters& parameters) -> float3 {
    const float3 upper = parameters.transfer.inverted != 0U ? log_curve_inverse(parameters.curve, color) : log_curve_forward(parameters.curve, color);
    return parameters.has_lower == 0U           ? upper
           : parameters.transfer.inverted != 0U ? metal::select(upper, lower_segment_decode(parameters, color), color < log_curve_forward(parameters.curve, float3(parameters.joint)))
                                                : metal::select(upper, lower_segment_encode(parameters, color), color < parameters.joint);
}
#endif
