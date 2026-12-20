#pragma once

#include "../../shading/primitives.h"

#ifdef __METAL_VERSION__
#include "../../shading/color.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Lower_segment_code : uint32_t { lower_segment_code_logarithmic, lower_segment_code_power } Lower_segment_code;

// --- [CONSTANTS] -----------------------------------------------------------------------

#ifdef __METAL_VERSION__
constexpr constant float st2084_m1 = 2610.0F / 16384.0F;
constexpr constant float st2084_m2 = 2523.0F / 32.0F;
constexpr constant float st2084_c1 = 3424.0F / 4096.0F;
constexpr constant float st2084_c2 = 2413.0F / 4096.0F * 32.0F;
constexpr constant float st2084_c3 = 2392.0F / 4096.0F * 32.0F;
constexpr constant float st2084_peak = 10000.0F;
constexpr constant float hlg_a = 0.17883277F;
constexpr constant float hlg_b = 1.0F - 4.0F * hlg_a;
constexpr constant float hlg_c = 0.55991073F;
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Log_curve_parameters {
    packed_float3 log2_slope;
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

static_assert(sizeof(Log_curve_parameters) == 76U && alignof(Log_curve_parameters) == 4U);
static_assert(sizeof(Dynamic_range_parameters) == 8U && alignof(Dynamic_range_parameters) == 4U);
static_assert(sizeof(Log_parameters) == 80U && alignof(Log_parameters) == 4U);
static_assert(sizeof(Exponent_parameters) == 40U && alignof(Exponent_parameters) == 4U);
static_assert(sizeof(Transfer_parameters) == 4U && alignof(Transfer_parameters) == 4U);
static_assert(sizeof(Transfer_gamma_parameters) == 12U && alignof(Transfer_gamma_parameters) == 4U);
static_assert(sizeof(Transfer_pq_parameters) == 12U && alignof(Transfer_pq_parameters) == 4U);
static_assert(sizeof(Transfer_hlg_parameters) == 24U && alignof(Transfer_hlg_parameters) == 4U);
static_assert(sizeof(Transfer_log_parameters) == 180U && alignof(Transfer_log_parameters) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
static inline auto log_curve_logarithmic(const Log_curve_parameters curve, const float3 linear) -> float3 {
    const float3 argument = metal::fma(float3(curve.lin_side_slope), linear, float3(curve.lin_side_offset));
    return metal::fma(float3(curve.log2_slope), metal::log2(metal::max(argument, FLT_MIN)), float3(curve.log_side_offset));
}

inline auto log_curve_forward(const Log_curve_parameters curve, const float3 linear) -> float3 {
    const float3 knee = float3(curve.lin_side_break);
    const bool3 toe = bool3(curve.has_camera != 0U) && linear <= knee;
    const float3 logged = log_curve_logarithmic(curve, metal::select(linear, knee, toe));
    return metal::select(logged, logged + float3(curve.linear_slope) * (linear - knee), toe);
}

inline auto log_curve_inverse(const Log_curve_parameters curve, const float3 encoded) -> float3 {
    const auto logarithmic = [&](const float3 code) {
        return (metal::exp2((code - float3(curve.log_side_offset)) / float3(curve.log2_slope)) - float3(curve.lin_side_offset)) / float3(curve.lin_side_slope);
    };
    const auto with_toe = [&] {
        const float3 knee = float3(curve.lin_side_break);
        const float3 joint = log_curve_logarithmic(curve, knee);
        const float3 slope = float3(curve.linear_slope);
        const bool3 toe = metal::select(encoded >= joint, encoded <= joint, slope > 0.0F);
        return metal::select(logarithmic(metal::select(encoded, joint, toe)), knee + safe_div(encoded - joint, slope), toe);
    };
    return curve.has_camera != 0U ? with_toe() : logarithmic(encoded);
}

inline auto log_applied(const float3 color, const Log_parameters parameters) -> float3 {
    return parameters.inverted != 0U ? log_curve_inverse(parameters.curve, color) : log_curve_forward(parameters.curve, color);
}

inline auto exponent_applied(const float3 color, const Exponent_parameters parameters) -> float3 {
    const bool forward = parameters.forward != 0U;
    const float3 power = float3(parameters.power);
    const float3 magnitude = parameters.mirror != 0U || parameters.pass_thru != 0U ? metal::abs(color) : color;
    const float3 curved =
        parameters.mon_curve != 0U ? power_curve_with_toe(magnitude, power, float3(parameters.offset), forward) : metal::fast::powr(metal::max(magnitude, 0.0F), forward ? power : 1.0F / power);
    return parameters.mirror != 0U ? metal::copysign(curved, color) : parameters.pass_thru != 0U ? metal::select(curved, color, color < 0.0F) : curved;
}

inline auto transfer_gamma_applied(const float3 color, const Transfer_gamma_parameters parameters) -> float3 {
    return power_curve_with_toe(color, float3(parameters.exponent), float3(parameters.offset), parameters.transfer.inverted != 0U);
}

inline auto pq_encoded(const float3 light, const Dynamic_range_parameters range) -> float3 {
    const float3 response = metal::powr(metal::saturate(light * (range.white / st2084_peak)), st2084_m1);
    const float3 numerator = metal::fma(float3(st2084_c2), response, float3(st2084_c1));
    return metal::powr(numerator / metal::fma(float3(st2084_c3), response, float3(1.0F)), st2084_m2);
}

inline auto pq_decoded(const float3 code, const Dynamic_range_parameters range) -> float3 {
    const float3 response = metal::powr(metal::saturate(code), 1.0F / st2084_m2);
    const float3 numerator = metal::max(response - st2084_c1, 0.0F);
    return metal::powr(numerator / metal::fma(float3(-st2084_c3), response, float3(st2084_c2)), 1.0F / st2084_m1) * (st2084_peak / range.white);
}

inline auto transfer_pq_applied(const float3 color, const Transfer_pq_parameters parameters) -> float3 {
    return parameters.transfer.inverted != 0U ? pq_decoded(color, parameters.range) : pq_encoded(color, parameters.range);
}

static inline auto hlg_oetf(const float3 light) -> float3 {
    const float3 argument = 12.0F * light;
    return metal::select(hlg_a * metal::log(metal::max(argument, 1.0F) - hlg_b) + hlg_c, metal::sqrt(argument * 0.25F), argument <= 1.0F);
}

static inline auto hlg_inverse_oetf(const float3 code) -> float3 {
    return metal::select((metal::exp((code - hlg_c) / hlg_a) + hlg_b) / 12.0F, code * code / 3.0F, code <= 0.5F);
}

inline auto transfer_hlg_applied(const float3 color, const Transfer_hlg_parameters parameters) -> float3 {
    const bool inverted = parameters.transfer.inverted != 0U;
    const float gamma = 1.2F + 0.42F * metal::log10(parameters.range.peak / 1000.0F);
    const float scale = parameters.range.white / parameters.range.peak;
    const float3 positive = metal::max(color, 0.0F);
    const float3 light = inverted ? hlg_inverse_oetf(positive) : positive * scale;
    const float luma = metal::dot(light, float3(parameters.luminance));
    const float exponent = inverted ? gamma : 1.0F / gamma;
    const float3 adapted = luma > 0.0F ? (light / luma) * metal::powr(luma, exponent) : float3(0.0F);
    return inverted ? adapted / scale : hlg_oetf(adapted);
}

inline auto transfer_aces_cc_applied(const float3 color, const Transfer_parameters parameters) -> float3 {
    constexpr float toe = 0x1p-16F;
    constexpr float slope = 17.52F;
    constexpr float offset = 9.72F;
    const auto decoded = [&] {
        const float3 power = metal::fma(color, float3(slope), float3(-offset));
        const float3 light = metal::exp2(power);
        return metal::select(metal::min(light, float(metal::numeric_limits<half>::max())), 2.0F * (light - toe), power <= -15.0F);
    };
    const auto encoded = [&] {
        const float3 light = metal::select(color, toe + metal::max(color, 0.0F) * 0.5F, color < 2.0F * toe);
        return (metal::log2(light) + offset) / slope;
    };
    return metal::select(parameters.inverted != 0U ? decoded() : encoded(), color, metal::isnan(color));
}

inline auto transfer_log_applied(const float3 color, const Transfer_log_parameters parameters) -> float3 {
    const bool inverse = parameters.transfer.inverted != 0U;
    const auto segment = [&](const Log_curve_parameters curve) { return inverse ? log_curve_inverse(curve, color) : log_curve_forward(curve, color); };
    const auto joined = [&] {
        const float3 joint = inverse ? log_curve_forward(parameters.curve, float3(parameters.joint)) : float3(parameters.joint);
        const bool3 rising = float3(parameters.curve.log2_slope) * float3(parameters.curve.lin_side_slope) > 0.0F;
        const bool3 below = metal::select(color < joint, color > joint, bool3(inverse) && !rising);
        const auto lower = [&]() -> float3 {
            return parameters.lower == lower_segment_code_logarithmic ? segment(parameters.below)
                : inverse ? metal::powr(metal::max(color / parameters.scale, 0.0F), 1.0F / parameters.exponent) - parameters.shift
                          : parameters.scale * metal::powr(metal::max(color + parameters.shift, 0.0F), parameters.exponent);
        };
        return metal::all(below) ? lower() : metal::any(below) ? metal::select(segment(parameters.curve), lower(), below) : segment(parameters.curve);
    };
    return parameters.has_lower != 0U ? joined() : segment(parameters.curve);
}
#endif
