#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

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

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) Lower_segment_code : uint32_t { lower_segment_code_logarithmic, lower_segment_code_power } Lower_segment_code;

typedef struct Log_curve_parameters {
    packed_float3 log2_slope;
    packed_float3 log_side_offset;
    packed_float3 linear_side_slope;
    packed_float3 linear_side_offset;
    uint32_t has_camera;
    packed_float3 linear_side_break;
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
    uint32_t passthrough;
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
    float black MEANING("Luminance of display black in candela per square meter");
} Transfer_hlg_parameters;

typedef struct Transfer_log_parameters {
    Transfer_parameters transfer;
    Log_curve_parameters curve;
    uint32_t has_lower_segment;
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
static_assert(sizeof(Transfer_hlg_parameters) == 28U && alignof(Transfer_hlg_parameters) == 4U);
static_assert(sizeof(Transfer_log_parameters) == 180U && alignof(Transfer_log_parameters) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline Log_curve_parameters agx_log_curve(void) {
    const float below = 10.0F;
    const float above = 15.0F;
    const float slope = 1.0F / (below + above);
#ifdef __METAL_VERSION__
    const float black = 0.18F * metal::exp2(-below);
    const float offset = -slope * metal::log2(black);
#else
    const float black = 0.18F * __builtin_exp2f(-below);
    const float offset = -slope * __builtin_log2f(black);
#endif
    const float toe = slope / (black * 0x1.62E430p-1F);
    const Log_curve_parameters curve = {
        .log2_slope = {slope, slope, slope},
        .log_side_offset = {offset, offset, offset},
        .linear_side_slope = {1.0F, 1.0F, 1.0F},
        .linear_side_offset = {0.0F, 0.0F, 0.0F},
        .has_camera = 1U,
        .linear_side_break = {black, black, black},
        .linear_slope = {toe, toe, toe},
    };
    return curve;
}

#ifdef __METAL_VERSION__
// --- [LOGARITHMIC_AND_POWER]

inline auto log_curve_applied(const Log_curve_parameters curve, const float3 value, const bool inverse) -> float3 {
    const float3 linear_scale(curve.linear_side_slope);
    const float3 linear_offset(curve.linear_side_offset);
    const float3 log_scale(curve.log2_slope);
    const float3 log_offset(curve.log_side_offset);
    const auto encode = [&](const float3 linear) { return metal::fma(log_scale, metal::log2(metal::max(metal::fma(linear_scale, linear, linear_offset), FLT_MIN)), log_offset); };
    const auto logarithmic = [&](const float3 sample) { return inverse ? (metal::exp2((sample - log_offset) / log_scale) - linear_offset) / linear_scale : encode(sample); };
    const auto camera = [&] {
        const float3 knee = float3(curve.linear_side_break);
        const float3 joint = encode(knee);
        const float3 slope = float3(curve.linear_slope);
        const float3 cut = inverse ? joint : knee;
        const bool3 toe = metal::select(value <= cut, value >= cut, bool3(inverse) && slope < 0.0F);
        const float3 offset = value - cut;
        const float3 linear = inverse ? knee + safe_div(offset, slope) : metal::fma(offset, slope, joint);
        return metal::select(logarithmic(metal::select(value, cut, toe)), linear, toe);
    };
    return curve.has_camera != 0U ? camera() : logarithmic(value);
}

inline auto log_applied(const float3 color, const Log_parameters parameters) -> float3 { return log_curve_applied(parameters.curve, color, parameters.inverted != 0U); }

inline auto exponent_applied(const float3 color, const Exponent_parameters parameters) -> float3 {
    const bool forward = parameters.forward != 0U;
    const float3 power = float3(parameters.power);
    const float3 magnitude = parameters.mirror != 0U || parameters.passthrough != 0U ? metal::abs(color) : color;
    const float3 curved =
        parameters.mon_curve != 0U ? power_curve_with_toe(magnitude, power, float3(parameters.offset), forward) : metal::fast::powr(metal::max(magnitude, 0.0F), forward ? power : 1.0F / power);
    return parameters.mirror != 0U ? metal::copysign(curved, color) : parameters.passthrough != 0U ? metal::select(curved, color, color < 0.0F) : curved;
}

inline auto transfer_gamma_applied(const float3 color, const Transfer_gamma_parameters parameters) -> float3 {
    return power_curve_with_toe(color, float3(parameters.exponent), float3(parameters.offset), parameters.transfer.inverted != 0U);
}

// --- [PQ]

inline auto pq_encoded(const float3 relative_light) -> float3 {
    const float3 response = metal::powr(metal::saturate(relative_light), st2084_m1);
    const float3 numerator = metal::fma(float3(st2084_c2), response, float3(st2084_c1));
    return metal::powr(numerator / metal::fma(float3(st2084_c3), response, float3(1.0F)), st2084_m2);
}

inline auto pq_encoded(const float3 light, const Dynamic_range_parameters range) -> float3 { return pq_encoded(light * (range.white / st2084_peak)); }

inline auto pq_decoded(const float3 code, const Dynamic_range_parameters range) -> float3 {
    const float3 response = metal::powr(metal::saturate(code), 1.0F / st2084_m2);
    const float3 numerator = metal::max(response - st2084_c1, 0.0F);
    return metal::powr(numerator / metal::fma(float3(-st2084_c3), response, float3(st2084_c2)), 1.0F / st2084_m1) * (st2084_peak / range.white);
}

inline auto transfer_pq_applied(const float3 color, const Transfer_pq_parameters parameters) -> float3 {
    return parameters.transfer.inverted != 0U ? pq_decoded(color, parameters.range) : pq_encoded(color, parameters.range);
}

// --- [HLG]

static inline auto hlg_oetf(const float3 light) -> float3 {
    constexpr float join = 1.0F / 12.0F;
    const float3 high = hlg_a * (metal::log(metal::max(light, join) - hlg_b / 12.0F) + metal::log(12.0F)) + hlg_c;
    return metal::select(high, metal::sqrt(3.0F * metal::min(light, join)), light <= join);
}

static inline auto hlg_inverse_oetf(const float3 code) -> float3 {
    const float3 high = metal::exp((code - hlg_c) / hlg_a - metal::log(12.0F)) + hlg_b / 12.0F;
    return metal::select(high, code * code / 3.0F, code <= 0.5F);
}

inline auto hlg_display(const float3 color, const Dynamic_range_parameters range, const float3 weights, const bool decode, const float black) -> float3 {
    const float relative_peak = range.peak / 1000.0F;
    const float gamma = relative_peak >= 0.4F && relative_peak <= 2.0F ? metal::fma(0.42F, metal::log10(relative_peak), 1.2F) : 1.2F * metal::powr(1.111F, metal::log2(relative_peak));
    const float lift = black > 0.0F ? metal::sqrt(3.0F * metal::powr(black / range.peak, 1.0F / gamma)) : 0.0F;
    const float signal_span = 1.0F - lift;
    const float scale = range.white / range.peak;
    const float3 light = decode ? hlg_inverse_oetf(metal::max(metal::fma(float3(signal_span), color, float3(lift)), 0.0F)) : metal::max(color, 0.0F) * scale;
    const float luma = metal::dot(light, weights);
    const float3 adapted = luma > 0.0F ? (light / luma) * metal::powr(luma, decode ? gamma : 1.0F / gamma) : float3(0.0F);
    return decode ? adapted / scale : (hlg_oetf(adapted) - lift) / signal_span;
}

inline auto transfer_hlg_applied(const float3 color, const Transfer_hlg_parameters parameters) -> float3 {
    return hlg_display(color, parameters.range, float3(parameters.luminance), parameters.transfer.inverted != 0U, parameters.black);
}

// --- [ACES]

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

// --- [STANDARD_LOG_TRANSFERS]

[[gnu::always_inline]] inline auto transfer_log_applied(const float3 color, const Transfer_log_parameters parameters) -> float3 {
    const bool inverse = parameters.transfer.inverted != 0U;
    const auto segment = [&](const Log_curve_parameters curve) { return log_curve_applied(curve, color, inverse); };
    const auto joined = [&] {
        const Log_curve_parameters curve = parameters.curve;
        const float3 knee(parameters.joint);
        const float3 joint = inverse ? log_curve_applied(curve, knee, false) : knee;
        const float3 slope =
            metal::select(float3(curve.log2_slope) * float3(curve.linear_side_slope), float3(curve.linear_slope), bool3(curve.has_camera != 0U) && knee <= float3(curve.linear_side_break));
        const bool3 rising = slope > 0.0F;
        const bool3 below = metal::select(color<joint, color> joint, bool3(inverse) && !rising);
        const auto lower = [&]() -> float3 {
            return parameters.lower == lower_segment_code_logarithmic ? segment(parameters.below)
                   : inverse                                          ? metal::powr(metal::max(color / parameters.scale, 0.0F), 1.0F / parameters.exponent) - parameters.shift
                                                                      : parameters.scale * metal::powr(metal::max(color + parameters.shift, 0.0F), parameters.exponent);
        };
        return metal::all(below) ? lower() : metal::any(below) ? metal::select(segment(parameters.curve), lower(), below) : segment(parameters.curve);
    };
    return parameters.has_lower_segment != 0U ? joined() : segment(parameters.curve);
}
#endif
