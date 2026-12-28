#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "spaces.h"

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

typedef enum __attribute__((enum_extensibility(closed))) shading_transfer_law : uint32_t {
    shading_transfer_law_linear,
    shading_transfer_law_power MEANING("Light is the code raised to an exponent, straight near 0 where offset is above 0. sRGB is 2.4 and 0.055"),
    shading_transfer_law_logarithmic MEANING("Equal steps of code double the light, as camera and working logs do"),
    shading_transfer_law_pq MEANING("SMPTE ST 2084"),
    shading_transfer_law_hlg MEANING("ARIB STD-B67 seen on a display of the stated peak and black")
} shading_transfer_law;

typedef enum __attribute__((enum_extensibility(closed))) shading_transfer_below : uint32_t {
    shading_transfer_below_continued MEANING("The curve goes on below 0 where it can"),
    shading_transfer_below_clipped MEANING("0"),
    shading_transfer_below_mirrored MEANING("The curve of the same light above 0, turned over"),
    shading_transfer_below_kept MEANING("Light and code are the same number")
} shading_transfer_below;

typedef enum __attribute__((enum_extensibility(closed))) shading_transfer_segment : uint32_t {
    shading_transfer_segment_none,
    shading_transfer_segment_logarithmic,
    shading_transfer_segment_power
} shading_transfer_segment;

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

typedef struct shading_transfer {
    shading_transfer_law law;
    shading_transfer_below below MEANING("What becomes of light below 0");
    float greatest MEANING("Light no code goes past, 0 for no bound");
    packed_float3 exponent MEANING("Exponent of a power law");
    packed_float3 offset MEANING("Offset of a power law, 0 for a power down to 0");
    Log_curve_parameters logarithm MEANING("Curve of a logarithmic law");
    shading_transfer_segment segment MEANING("Law that takes the place of the logarithm below the joint");
    float joint MEANING("Light where the lower segment ends");
    Log_curve_parameters lower MEANING("Curve of a logarithmic lower segment");
    packed_float3 power MEANING("Scale, shift and exponent of a power as the lower segment. Its code is scale (light + shift) to the exponent");
    Dynamic_range_parameters range MEANING("Luminance of a level of 1 and of the display's peak, in cd/m2, for ST 2084 and HLG");
    float black MEANING("Luminance of the display's black in cd/m2, for HLG");
    packed_float3 luminance MEANING("Luminance of each primary, for HLG");
} shading_transfer;

static_assert(sizeof(Log_curve_parameters) == 76U && alignof(Log_curve_parameters) == 4U);
static_assert(sizeof(Dynamic_range_parameters) == 8U && alignof(Dynamic_range_parameters) == 4U);
static_assert(sizeof(shading_transfer) == 232U && alignof(shading_transfer) == 4U);
static_assert(__builtin_offsetof(shading_transfer, logarithm) == 36U && __builtin_offsetof(shading_transfer, segment) == 112U && __builtin_offsetof(shading_transfer, lower) == 120U);
static_assert(__builtin_offsetof(shading_transfer, power) == 196U && __builtin_offsetof(shading_transfer, range) == 208U && __builtin_offsetof(shading_transfer, luminance) == 220U);

// --- [PRESETS] -------------------------------------------------------------------------

PRESET shading_transfer shading_transfer_acescc = {
    .law = shading_transfer_law_logarithmic,
    .below = shading_transfer_below_clipped,
    .greatest = 65504.0F,
    .exponent = {0.0F, 0.0F, 0.0F},
    .offset = {0.0F, 0.0F, 0.0F},
    .logarithm =
        {.log2_slope = {1.0F / 17.52F, 1.0F / 17.52F, 1.0F / 17.52F},
            .log_side_offset = {9.72F / 17.52F, 9.72F / 17.52F, 9.72F / 17.52F},
            .linear_side_slope = {1.0F, 1.0F, 1.0F},
            .linear_side_offset = {0.0F, 0.0F, 0.0F},
            .has_camera = 0U,
            .linear_side_break = {0.0F, 0.0F, 0.0F},
            .linear_slope = {0.0F, 0.0F, 0.0F}},
    .segment = shading_transfer_segment_logarithmic,
    .joint = 0x1p-15F,
    .lower =
        {.log2_slope = {1.0F / 17.52F, 1.0F / 17.52F, 1.0F / 17.52F},
            .log_side_offset = {9.72F / 17.52F, 9.72F / 17.52F, 9.72F / 17.52F},
            .linear_side_slope = {0.5F, 0.5F, 0.5F},
            .linear_side_offset = {0x1p-16F, 0x1p-16F, 0x1p-16F},
            .has_camera = 0U,
            .linear_side_break = {0.0F, 0.0F, 0.0F},
            .linear_slope = {0.0F, 0.0F, 0.0F}},
    .power = {0.0F, 0.0F, 0.0F},
    .range = {.white = 0.0F, .peak = 0.0F},
    .black = 0.0F,
    .luminance = {0.0F, 0.0F, 0.0F}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
// --- [LAWS]

static inline auto power_curve_with_toe(const float3 magnitude, const float3 power, const float3 offset, const bool forward) -> float3 {
    const float3 spread = 1.0F + offset;
    const bool3 has_toe = offset > 0.0F && power > 1.0F;
    const float3 knee = metal::select(float3(1.0F), offset, has_toe) / metal::select(float3(1.0F), power - 1.0F, has_toe);
    const float3 gain = power / spread;
    const float3 slope = gain * metal::powr(knee * gain, power - 1.0F);
    const bool3 upper = has_toe && magnitude >= (forward ? knee : knee * slope);
    const float3 sample = metal::select(metal::max(magnitude, 0.0F), forward ? (magnitude + offset) / spread : magnitude, upper);
    const float3 raised = metal::fast::powr(sample, forward ? power : 1.0F / power);
    return metal::select(forward ? raised : metal::select(raised, spread * raised - offset, upper), forward ? magnitude * slope : magnitude / slope, has_toe && !upper);
}

static inline auto log_curve_applied(const Log_curve_parameters curve, const float3 value, const bool inverse) -> float3 {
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

static inline auto pq_encoded(const float3 relative_light) -> float3 {
    const float3 response = metal::powr(metal::saturate(relative_light), st2084_m1);
    const float3 numerator = metal::fma(float3(st2084_c2), response, float3(st2084_c1));
    return metal::powr(numerator / metal::fma(float3(st2084_c3), response, float3(1.0F)), st2084_m2);
}

static inline auto pq_encoded(const float3 light, const Dynamic_range_parameters range) -> float3 { return pq_encoded(light * (range.white / st2084_peak)); }

static inline auto pq_decoded(const float3 code, const Dynamic_range_parameters range) -> float3 {
    const float3 response = metal::powr(metal::saturate(code), 1.0F / st2084_m2);
    const float3 numerator = metal::max(response - st2084_c1, 0.0F);
    return metal::powr(numerator / metal::fma(float3(-st2084_c3), response, float3(st2084_c2)), 1.0F / st2084_m1) * (st2084_peak / range.white);
}

static inline auto hlg_oetf(const float3 light) -> float3 {
    constexpr float join = 1.0F / 12.0F;
    const float3 high = hlg_a * (metal::log(metal::max(light, join) - hlg_b / 12.0F) + metal::log(12.0F)) + hlg_c;
    return metal::select(high, metal::sqrt(3.0F * metal::min(light, join)), light <= join);
}

static inline auto hlg_inverse_oetf(const float3 code) -> float3 {
    const float3 high = metal::exp((code - hlg_c) / hlg_a - metal::log(12.0F)) + hlg_b / 12.0F;
    return metal::select(high, code * code / 3.0F, code <= 0.5F);
}

static inline auto hlg_display(const float3 color, const Dynamic_range_parameters range, const float3 weights, const bool decode, const float black) -> float3 {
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

static inline auto segmented_log(const float3 value, const shading_transfer transfer, const bool inverse) -> float3 {
    const Log_curve_parameters curve = transfer.logarithm;
    const auto joined = [&] {
        const float3 knee(transfer.joint);
        const float3 joint = inverse ? log_curve_applied(curve, knee, false) : knee;
        const bool3 straight = bool3(curve.has_camera != 0U) && knee <= float3(curve.linear_side_break);
        const float3 slope = metal::select(float3(curve.log2_slope) * float3(curve.linear_side_slope), float3(curve.linear_slope), straight);
        const bool3 below = metal::select(value<joint, value> joint, bool3(inverse) && slope <= 0.0F);
        const float3 power = float3(transfer.power);
        const auto raised = [&] { return inverse ? metal::powr(metal::max(value / power.x, 0.0F), 1.0F / power.z) - power.y : power.x * metal::powr(metal::max(value + power.y, 0.0F), power.z); };
        const float3 lower = transfer.segment == shading_transfer_segment_logarithmic ? log_curve_applied(transfer.lower, value, inverse) : raised();
        return metal::select(log_curve_applied(curve, value, inverse), lower, below);
    };
    return transfer.segment != shading_transfer_segment_none ? joined() : log_curve_applied(curve, value, inverse);
}

// --- [TRANSFER]

static inline auto transfer_applied(const float3 value, const shading_transfer transfer, const bool inverse) -> float3 {
    const auto shaped = [&](const float3 held) {
        switch (transfer.law) {
        case shading_transfer_law_linear:
            return held;
        case shading_transfer_law_power:
            return power_curve_with_toe(held, float3(transfer.exponent), float3(transfer.offset), inverse);
        case shading_transfer_law_logarithmic:
            return segmented_log(held, transfer, inverse);
        case shading_transfer_law_pq:
            return inverse ? pq_decoded(held, transfer.range) : pq_encoded(held, transfer.range);
        case shading_transfer_law_hlg:
            return hlg_display(held, transfer.range, float3(transfer.luminance), inverse, transfer.black);
        }
    };
    const auto placed = [&] {
        switch (transfer.below) {
        case shading_transfer_below_continued:
            return shaped(value);
        case shading_transfer_below_clipped:
            return inverse ? metal::max(shaped(value), 0.0F) : shaped(metal::max(value, 0.0F));
        case shading_transfer_below_mirrored:
            return metal::copysign(shaped(metal::abs(value)), value);
        case shading_transfer_below_kept:
            return metal::select(shaped(metal::abs(value)), value, value < 0.0F);
        }
    };
    const float3 found = placed();
    return metal::select(inverse && transfer.greatest > 0.0F ? metal::min(found, transfer.greatest) : found, value, metal::isnan(value));
}

static inline auto transfer_encoded(const float3 light, const shading_transfer transfer) -> float3 { return transfer_applied(light, transfer, false); }

static inline auto transfer_decoded(const float3 code, const shading_transfer transfer) -> float3 { return transfer_applied(code, transfer, true); }

static inline auto transfer_encoded(const float4 color, const shading_transfer transfer) -> float4 {
    return map_unpremultiplied(color, [&](const float3 light) { return transfer_encoded(light, transfer); });
}

static inline auto transfer_decoded(const float4 color, const shading_transfer transfer) -> float4 {
    return map_unpremultiplied(color, [&](const float3 code) { return transfer_decoded(code, transfer); });
}
#endif
