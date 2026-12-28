#pragma once

#include "graphics/shading/color/transfers.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Imaging_transfer {
    shading_transfer curve;
    uint32_t inverted MEANING("1 turns codes into light, 0 light into codes");
} Imaging_transfer;

typedef enum __attribute__((enum_extensibility(closed))) Lower_segment_code : uint32_t { lower_segment_code_logarithmic, lower_segment_code_power } Lower_segment_code;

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

static_assert(sizeof(Imaging_transfer) == 236U && alignof(Imaging_transfer) == 4U);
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
inline auto transferred(const float3 color, const Imaging_transfer step) -> float3 { return transfer_applied(color, step.curve, step.inverted != 0U); }

// --- [LOGARITHMIC_AND_POWER]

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

// --- [HIGH_DYNAMIC_RANGE]

inline auto transfer_pq_applied(const float3 color, const Transfer_pq_parameters parameters) -> float3 {
    return parameters.transfer.inverted != 0U ? pq_decoded(color, parameters.range) : pq_encoded(color, parameters.range);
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
