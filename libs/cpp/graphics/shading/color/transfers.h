#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"
#include "spaces.h"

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

typedef struct shading_log_curve {
    packed_float3 log2_slope;
    packed_float3 log_side_offset;
    packed_float3 linear_side_slope;
    packed_float3 linear_side_offset;
    uint32_t has_camera;
    packed_float3 linear_side_break;
    packed_float3 linear_slope;
#ifdef __METAL_VERSION__
    auto operator()(float3 value, bool inverse) const -> float3;
#endif
} shading_log_curve;

typedef struct shading_dynamic_range {
    float white;
    float peak;
} shading_dynamic_range;

typedef struct shading_transfer {
    shading_transfer_law law;
    shading_transfer_below below MEANING("What becomes of light below 0");
    float greatest PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Light no code goes past, 0 for no bound");
    packed_float3 exponent PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Exponent of a power law");
    packed_float3 offset PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Offset of a power law, 0 for a power down to 0");
    shading_log_curve logarithm MEANING("Curve of a logarithmic law");
    shading_transfer_segment segment MEANING("Law that takes the place of the logarithm below the joint");
    float joint PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Light where the lower segment ends");
    shading_log_curve lower MEANING("Curve of a logarithmic lower segment");
    packed_float3 power PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Scale, shift and exponent of a power as the lower segment. Its code is scale (light + shift) to the exponent")
        LANES("scale", "shift", "exponent");
    shading_dynamic_range range MEANING("Luminance of a level of 1 and of the display's peak, in cd/m2, for ST 2084 and HLG");
    float black PARAMETER(parameter_unit_candela_per_square_meter, 0.0F, __FLT_MAX__, "Luminance of the display's black, for HLG");
    packed_float3 luminance PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Luminance of each primary, for HLG");
} shading_transfer;

static_assert(sizeof(shading_log_curve) == 76U && alignof(shading_log_curve) == 4U);
static_assert(sizeof(shading_dynamic_range) == 8U && alignof(shading_dynamic_range) == 4U);
static_assert(sizeof(shading_transfer) == 232U && alignof(shading_transfer) == 4U);
static_assert(__builtin_offsetof(shading_transfer, logarithm) == 36U && __builtin_offsetof(shading_transfer, segment) == 112U && __builtin_offsetof(shading_transfer, lower) == 120U);
static_assert(__builtin_offsetof(shading_transfer, power) == 196U && __builtin_offsetof(shading_transfer, range) == 208U && __builtin_offsetof(shading_transfer, luminance) == 220U);

// --- [VALUES] --------------------------------------------------------------------------

PRESET(shading_log_curve, working_logarithm) = {
    .log2_slope = {0.04F, 0.04F, 0.04F},
    .log_side_offset = {0.49895725F, 0.49895725F, 0.49895725F},
    .linear_side_slope = {1.0F, 1.0F, 1.0F},
    .has_camera = 1U,
    .linear_side_break = {0.00017578125F, 0.00017578125F, 0.00017578125F},
    .linear_slope = {328.29327F, 328.29327F, 328.29327F}
};
PRESET(shading_transfer, acescc) = {
    .law = shading_transfer_law_logarithmic,
    .below = shading_transfer_below_clipped,
    .greatest = 65504.0F,
    .logarithm = {.log2_slope = {1.0F / 17.52F, 1.0F / 17.52F, 1.0F / 17.52F}, .log_side_offset = {9.72F / 17.52F, 9.72F / 17.52F, 9.72F / 17.52F}, .linear_side_slope = {1.0F, 1.0F, 1.0F}},
    .segment = shading_transfer_segment_logarithmic,
    .joint = 0x1p-15F,
    .lower = {
        .log2_slope = {1.0F / 17.52F, 1.0F / 17.52F, 1.0F / 17.52F},
        .log_side_offset = {9.72F / 17.52F, 9.72F / 17.52F, 9.72F / 17.52F},
        .linear_side_slope = {0.5F, 0.5F, 0.5F},
        .linear_side_offset = {0x1p-16F, 0x1p-16F, 0x1p-16F}
    }
};

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Hybrid_log_gamma {
    shading_dynamic_range range;
    float black;
    float3 luminance;

    auto encoded(const float3 light) const -> float3 { return (signal(adapted(metal::max(light, 0.0F) * scale(), 1.0F / gamma())) - lift()) / (1.0F - lift()); }

    auto decoded(const float3 code) const -> float3 { return adapted(light(metal::max(metal::fma(float3(1.0F - lift()), code, float3(lift())), 0.0F)), gamma()) / scale(); }

private:
    static constexpr constant float a = 0.17883277F;
    static constexpr constant float b = 1.0F - 4.0F * a;
    static constexpr constant float c = 0.55991073F;

    auto scale() const -> float { return range.white / range.peak; }

    auto gamma() const -> float {
        const float bright = range.peak / 1000.0F;
        return bright >= 0.4F && bright <= 2.0F ? metal::fma(0.42F, metal::log10(bright), 1.2F) : 1.2F * metal::powr(1.111F, metal::log2(bright));
    }

    auto lift() const -> float { return black > 0.0F ? metal::sqrt(3.0F * metal::powr(black / range.peak, 1.0F / gamma())) : 0.0F; }

    auto adapted(const float3 light, const float power) const -> float3 {
        const float level = metal::dot(light, luminance);
        return level > 0.0F ? (light / level) * metal::powr(level, power) : float3(0.0F);
    }

    static auto signal(const float3 light) -> float3 {
        constexpr float join = 1.0F / 12.0F;
        const float3 high = a * (metal::log(metal::max(light, join) - b / 12.0F) + metal::log(12.0F)) + c;
        return metal::select(high, metal::sqrt(3.0F * metal::min(light, join)), light <= join);
    }

    static auto light(const float3 signal) -> float3 { return metal::select(metal::exp((signal - c) / a - metal::log(12.0F)) + b / 12.0F, signal * signal / 3.0F, signal <= 0.5F); }
};

struct Perceptual_quantizer {
    float white MEANING("Luminance of a level of 1 in cd/m2") = 1.0F;

    auto encoded(const float3 light) const -> float3 {
        const float3 response = metal::powr(metal::saturate(light * (white / peak)), m1);
        return metal::powr(metal::fma(float3(c2), response, float3(c1)) / metal::fma(float3(c3), response, float3(1.0F)), m2);
    }

    auto decoded(const float3 code) const -> float3 {
        const float3 response = metal::powr(metal::saturate(code), 1.0F / m2);
        return metal::powr(metal::max(response - c1, 0.0F) / metal::fma(float3(-c3), response, float3(c2)), 1.0F / m1) * (peak / white);
    }

private:
    static constexpr constant float m1 = 2610.0F / 16384.0F;
    static constexpr constant float m2 = 2523.0F / 32.0F;
    static constexpr constant float c1 = 3424.0F / 4096.0F;
    static constexpr constant float c2 = 2413.0F / 4096.0F * 32.0F;
    static constexpr constant float c3 = 2392.0F / 4096.0F * 32.0F;
    static constexpr constant float peak = 10000.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto shading_log_curve::operator()(const float3 value, const bool inverse) const -> float3 {
    const float3 linear_scale(linear_side_slope);
    const float3 linear_offset(linear_side_offset);
    const float3 log_scale(log2_slope);
    const float3 log_offset(log_side_offset);
    const auto encode = [&](const float3 linear) { return metal::fma(log_scale, metal::log2(metal::max(metal::fma(linear_scale, linear, linear_offset), FLT_MIN)), log_offset); };
    const auto logarithmic = [&](const float3 sample) { return inverse ? (metal::exp2((sample - log_offset) / log_scale) - linear_offset) / linear_scale : encode(sample); };
    const auto camera = [&] {
        const float3 knee = float3(linear_side_break);
        const float3 joint = encode(knee);
        const float3 slope = float3(linear_slope);
        const float3 cut = inverse ? joint : knee;
        const bool3 toe = metal::select(value <= cut, value >= cut, bool3(inverse) && slope < 0.0F);
        const float3 offset = value - cut;
        const float3 linear = inverse ? knee + safe_div(offset, slope) : metal::fma(offset, slope, joint);
        return metal::select(logarithmic(metal::select(value, cut, toe)), linear, toe);
    };
    return has_camera != 0U ? camera() : logarithmic(value);
}

[[gnu::always_inline]] static inline auto transfer_applied(const float3 value, const shading_transfer transfer, const bool inverse) -> float3 {
    const auto powered = [&](const float3 held) __attribute__((always_inline)) {
        const float3 power(transfer.exponent);
        const float3 offset(transfer.offset);
        const float3 spread = 1.0F + offset;
        const bool3 has_toe = offset > 0.0F && power > 1.0F;
        const float3 knee = metal::select(float3(1.0F), offset, has_toe) / metal::select(float3(1.0F), power - 1.0F, has_toe);
        const float3 gain = power / spread;
        const float3 slope = gain * metal::powr(knee * gain, power - 1.0F);
        const bool3 upper = has_toe && held >= (inverse ? knee : knee * slope);
        const float3 sample = metal::select(metal::max(held, 0.0F), inverse ? (held + offset) / spread : held, upper);
        const float3 raised = metal::fast::powr(sample, inverse ? power : 1.0F / power);
        return metal::select(inverse ? raised : metal::select(raised, spread * raised - offset, upper), inverse ? held * slope : held / slope, has_toe && !upper);
    };
    const auto logarithmic = [&](const float3 held) __attribute__((always_inline)) {
        const shading_log_curve curve = transfer.logarithm;
        const auto joined = [&]() __attribute__((always_inline)) {
            const float3 knee(transfer.joint);
            const float3 joint = inverse ? curve(knee, false) : knee;
            const bool3 straight = bool3(curve.has_camera != 0U) && knee <= float3(curve.linear_side_break);
            const float3 slope = metal::select(float3(curve.log2_slope) * float3(curve.linear_side_slope), float3(curve.linear_slope), straight);
            const bool3 below = metal::select(held<joint, held> joint, bool3(inverse) && slope <= 0.0F);
            const float3 power(transfer.power);
            const auto raised = [&] { return inverse ? metal::powr(metal::max(held / power.x, 0.0F), 1.0F / power.z) - power.y : power.x * metal::powr(metal::max(held + power.y, 0.0F), power.z); };
            return metal::select(curve(held, inverse), transfer.segment == shading_transfer_segment_logarithmic ? transfer.lower(held, inverse) : raised(), below);
        };
        return transfer.segment != shading_transfer_segment_none ? joined() : curve(held, inverse);
    };
    const auto shaped = [&](const float3 held) __attribute__((always_inline)) {
        const Perceptual_quantizer quantizer{transfer.range.white};
        const Hybrid_log_gamma hybrid{transfer.range, transfer.black, float3(transfer.luminance)};
        switch (transfer.law) {
        case shading_transfer_law_linear:
            return held;
        case shading_transfer_law_power:
            return powered(held);
        case shading_transfer_law_logarithmic:
            return logarithmic(held);
        case shading_transfer_law_pq:
            return inverse ? quantizer.decoded(held) : quantizer.encoded(held);
        case shading_transfer_law_hlg:
            return inverse ? hybrid.decoded(held) : hybrid.encoded(held);
        }
    };
    const auto placed = [&]() __attribute__((always_inline)) {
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

[[gnu::always_inline]] static inline auto transfer_encoded(const float3 light, const shading_transfer transfer) -> float3 { return transfer_applied(light, transfer, false); }

[[gnu::always_inline]] static inline auto transfer_decoded(const float3 code, const shading_transfer transfer) -> float3 { return transfer_applied(code, transfer, true); }

[[gnu::always_inline]] static inline auto transfer_encoded(const float4 color, const shading_transfer transfer) -> float4 {
    return map_unpremultiplied(color, [&](const float3 light) { return transfer_encoded(light, transfer); });
}

[[gnu::always_inline]] static inline auto transfer_decoded(const float4 color, const shading_transfer transfer) -> float4 {
    return map_unpremultiplied(color, [&](const float3 code) { return transfer_decoded(code, transfer); });
}
#endif
