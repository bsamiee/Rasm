#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"

#include "field.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"

#include "filtered.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [NUMBERS]

typedef struct field_value {
    packed_float4 value PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Number, vector or color it gives everywhere, a single number in all four lanes");
    float least PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Least value a slider offers, in its unit");
    float most PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Greatest value a slider offers");
    parameter_unit unit;
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} field_value;

static_assert(sizeof(field_value) == 28U && alignof(field_value) == 4U);

// --- [CLOCKS]

typedef struct LANES("seconds", "steps", "shutter", "turn") field_time {
    uint32_t clock FIELD("Field whose seconds it moves, counted from 1, 0 for the time of the picture");
    float offset PARAMETER(parameter_unit_second,
        -INFINITY,
        INFINITY,
        "Seconds later at which everything happens. Following identity it staggers copies, following place or the way along a stroke it sweeps, draws on or scans a slit") USUAL(-5.0F, 5.0F)
        SUBJECT(motion);
    float pace PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Seconds that pass here for each second of its clock, below 0 to run back") USUAL(-2.0F, 2.0F) SUBJECT(motion);
    float hold PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time one moment stays, 1/12 for animation on twos and lines that boil, 0 to run on") USUAL(0.0F, 0.5F) SUBJECT(motion);
    float period PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time after which it starts over, 0 for never") USUAL(0.0F, 10.0F) SUBJECT(motion);
    uint32_t returning MEANING("1 to run every second period back to its start");
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} field_time;

static_assert(sizeof(field_time) == 24U && alignof(field_time) == 4U);

// --- [RAMPS]

typedef enum __attribute__((enum_extensibility(closed))) field_ramp_shape : uint32_t {
    field_ramp_shape_linear MEANING("Way from the start toward the end"),
    field_ramp_shape_radial MEANING("Distance from the start to any side"),
    field_ramp_shape_conic MEANING("Turn about the start, from 0 on the way to the end round to 1")
} field_ramp_shape;

typedef enum __attribute__((enum_extensibility(closed))) field_repeat : uint32_t {
    field_repeat_continued MEANING("Runs on past both ends"),
    field_repeat_held MEANING("Stays at its ends"),
    field_repeat_repeated MEANING("Starts over"),
    field_repeat_mirrored MEANING("Runs back, then starts over")
} field_repeat;

typedef struct LANES("length", "share") field_ramp {
    field_ramp_shape shape SUBJECT(pattern);
    field_repeat past MEANING("What follows past its ends") SUBJECT(pattern);
    field_basis basis;
    packed_float3 start PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Place it starts at, in the lengths of its basis") SUBJECT(pattern);
    packed_float3 end PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Place it reaches its whole length at") SUBJECT(pattern) PER_PIECE;
    uint32_t along FIELD("Field whose first lane it measures in place of the way from its start, so that any field repeats at its length, counted from 1, 0 for that way");
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} field_ramp;

static_assert(sizeof(field_ramp) == 40U && alignof(field_ramp) == 4U && __builtin_offsetof(field_ramp, along) == 36U);

// --- [COMBINATIONS]

typedef enum __attribute__((enum_extensibility(closed))) field_operation : uint32_t {
    field_operation_over MEANING("The second, so the share and the mask mix the two"),
    field_operation_sum,
    field_operation_difference MEANING("The first less the second"),
    field_operation_product,
    field_operation_quotient MEANING("The first over the second, 0 where the second is 0"),
    field_operation_power MEANING("The first raised to the second"),
    field_operation_least,
    field_operation_greatest,
    field_operation_apart MEANING("How far apart they are"),
    field_operation_above MEANING("1 where the first is above the second, 0 where it is below"),
    field_operation_united MEANING("Share that either covers, of two shares that fall independently"),
    field_operation_length MEANING("Length of the way they are the two sides of, as the speed of a motion across and down"),
    field_operation_heading MEANING("Turn of that way, from 0 along the first round to 1, 0 where it has no length")
} field_operation;

typedef struct field_combination {
    field_operation operation SUBJECT(pattern);
    uint32_t first FIELD("Field it starts from, counted from 1");
    uint32_t second FIELD("Field joined to it, counted from 1, 0 for the plain value below");
    uint32_t mask FIELD("Field from 0 to 1 that says where the answer holds, counted from 1, 0 for everywhere");
    field_lane first_lane;
    field_lane second_lane;
    field_lane mask_lane;
    packed_float4 other PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Value taken where the second names no field, a single number in all four lanes");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the answer, the rest staying as the first") SUBJECT(pattern);
    float softness PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Width, in the unit of the fields, over which a comparison turns and a least or a greatest rounds its corner") SUBJECT(pattern);
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
    auto combined(const Field_sample& a, const Field_sample& b, const Field_sample& veil, bool linked) const -> Field_sample;
    auto rates(float4 a, float4 b, float4 hidden) const -> struct Joined_rates;
#endif
} field_combination;

static_assert(sizeof(field_combination) == 52U && alignof(field_combination) == 4U && __builtin_offsetof(field_combination, share) == 44U);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CLOCKS]

static inline packed_float4 field_time_moved(const field_time timing, const float seconds, const float shutter) {
    const float settled = 0x1p-10F;
    const float moved = (seconds - timing.offset) * timing.pace;
    const float turn = timing.period > 0.0F ? __builtin_floorf(moved / timing.period) : 0.0F;
    const float within = timing.period > 0.0F ? moved - turn * timing.period : moved;
    const float back = timing.returning != 0U && turn - 2.0F * __builtin_floorf(0.5F * turn) > 0.0F ? timing.period - within : within;
    const float step = timing.hold > 0.0F ? __builtin_floorf(back / timing.hold + settled) : 0.0F;
    const packed_float4 found = {
        timing.hold > 0.0F ? step * timing.hold : back,
        step + (timing.hold > 0.0F && timing.period > 0.0F ? turn * __builtin_ceilf(timing.period / timing.hold) : 0.0F),
        timing.hold > 0.0F ? 0.0F : __builtin_fabsf(timing.pace) * shutter,
        turn
    };
    return found;
}

// --- [COMBINATIONS]

MEANING("What two numbers make, a comparison turning and a least or a greatest rounding its corner over a width") static inline float field_combination_joined(
    const field_operation operation, const float first, const float second, const float width) {
    switch (operation) {
    case field_operation_over:
        return second;
    case field_operation_sum:
        return first + second;
    case field_operation_difference:
        return first - second;
    case field_operation_product:
        return first * second;
    case field_operation_quotient:
        return second != 0.0F ? first / second : 0.0F;
    case field_operation_power:
        return SCALAR(pow)(SCALAR(fmax)(first, 0.0F), second);
    case field_operation_least:
    case field_operation_greatest: {
        const float apart = SCALAR(fabs)(first - second);
        const float overlap = width > apart ? 1.0F - apart / width : 0.0F;
        const float corner = 0.25F * width * overlap * overlap;
        return operation == field_operation_least ? SCALAR(fmin)(first, second) - corner : SCALAR(fmax)(first, second) + corner;
    }
    case field_operation_apart:
        return SCALAR(fabs)(first - second);
    case field_operation_above: {
        const float level = width > 0.0F ? SCALAR(fmin)(SCALAR(fmax)((first - second) / width + 0.5F, 0.0F), 1.0F) : first > second ? 1.0F : first < second ? 0.0F : 0.5F;
        return level * level * (3.0F - 2.0F * level);
    }
    case field_operation_united:
        return first + second - first * second;
    case field_operation_length:
        return SCALAR(sqrt)(first * first + second * second);
    case field_operation_heading: {
        const float turned = PRECISE(atan2)(second, first) / math_tau;
        return turned < 0.0F ? turned + 1.0F : turned;
    }
    }
    return second;
}

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Joined_rates {
    float4 level;
    float4 first;
    float4 second;
    float4 mixed = 0.0F;
    float2 bend = 0.0F;
    float4 hidden = 0.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NUMBERS]

template <typename Read>
[[gnu::always_inline]] inline auto field_value::operator()(const Field_site, const Read) const -> Field_sample {
    return Field_sample(float4(value));
}

// --- [CLOCKS]

template <typename Read>
[[gnu::always_inline]] inline auto field_time::operator()(const Field_site at, const Read read) const -> Field_sample {
    const Field_site now = read.timed(at, clock);
    const float4 found(field_time_moved(*this, now.time, now.shutter));
    return Field_sample(found, metal::float2x4(0.0F), float4(found.z * found.z / 12.0F, 0.0F, 0.0F, 0.0F));
}

// --- [RAMPS]

template <typename Read>
[[gnu::always_inline]] inline auto field_ramp::operator()(const Field_site at, const Read read) const -> Field_sample {
    const float3 way = float3(end) - float3(start);
    const float reach = metal::length(way);
    const auto laid = [&]() -> Dual<2> {
        const Dual_vector<3, 2> offset = place_duals(read.placed(at, basis)) - float3(start);
        switch (shape) {
        case field_ramp_shape_linear:
            return dot(offset, safe_normalize(way));
        case field_ramp_shape_radial:
            return length(offset);
        case field_ramp_shape_conic: {
            const float2 axis = reach > 0.0F ? safe_normalize(way).xy : float2(1.0F, 0.0F);
            const Dual<2> found = turn(offset[0] * axis.x + offset[1] * axis.y, offset[1] * axis.x - offset[0] * axis.y);
            return found.value < 0.0F ? found + 1.0F : found;
        }
        }
    };
    const Dual<2> level = along != 0U ? read.before(along).lane(field_lane_x) : laid();
    const float whole = along == 0U && shape == field_ramp_shape_conic ? 1.0F : reach;
    const Dual<2> share = whole > 0.0F ? level / whole : Dual<2>(float(level.value >= 0.0F));
    const auto cycled = [&] {
        const bool mirrored = past == field_repeat_mirrored;
        const auto periods = mirrored ? share * 0.5F : share;
        const Blur blur = Blur::of(periods.slope, periods.variance);
        const auto seen = past == field_repeat_held ? ramp_form().averaged(periods.value, blur) : wave_form(mirrored ? 0.5F : 1.0F, 0.0F, mirrored ? 0.5F : 0.0F).averaged(periods.value, blur);
        return beyond_slope(seen.applied(periods));
    };
    const Dual<2> passed = past == field_repeat_continued ? share : cycled();
    return Field_sample(past == field_repeat_continued || whole <= 0.0F ? level : passed * whole, passed);
}

// --- [COMBINATIONS]

inline auto field_combination::rates(const float4 a, const float4 b, const float4 hidden) const -> Joined_rates {
    switch (operation) {
    case field_operation_over:
        return {b, float4(0.0F), float4(1.0F)};
    case field_operation_sum:
        return {a + b, float4(1.0F), float4(1.0F)};
    case field_operation_difference:
        return {a - b, float4(1.0F), float4(-1.0F)};
    case field_operation_product:
        return {a * b, b, a, float4(1.0F)};
    case field_operation_quotient: {
        const float4 inverse = safe_div(float4(1.0F), b);
        const float4 level = metal::select(a / metal::select(b, float4(1.0F), b == 0.0F), float4(0.0F), b == 0.0F);
        return {level, inverse, -level * inverse, -inverse * inverse, float2(0.0F, 2.0F * level.x * inverse.x * inverse.x)};
    }
    case field_operation_power: {
        const float4 base = metal::max(a, 0.0F);
        const float4 level = metal::pow(base, b);
        const float4 rate = safe_div(b * level, base);
        const float4 growth = metal::select(float4(0.0F), metal::log(metal::max(base, FLT_MIN)), base > 0.0F);
        return {level, rate, level * growth, safe_div(level * (1.0F + b * growth), base), float2(safe_div((b.x - 1.0F) * rate.x, base.x), level.x * growth.x * growth.x)};
    }
    case field_operation_least:
    case field_operation_greatest: {
        const float side = operation == field_operation_least ? 1.0F : -1.0F;
        const float4 width = metal::sqrt(softness * softness + (8.0F / M_PI_F) * hidden);
        const float4 apart = side * (a - b);
        const float4 overlap = metal::saturate(1.0F - safe_div(metal::abs(apart), width, float4(1.0F)));
        const float4 taken = metal::select(0.5F * overlap, 1.0F - 0.5F * overlap, apart < 0.0F);
        const float4 bend = -side * metal::select(float4(0.0F), safe_div(float4(0.5F), width), overlap > 0.0F);
        return {side * (metal::min(side * a, side * b) - 0.25F * width * overlap * overlap), taken, 1.0F - taken, -bend, bend.xx};
    }
    case field_operation_apart:
        return {metal::abs(a - b), metal::sign(a - b), metal::sign(b - a)};
    case field_operation_above: {
        const float4 squared = softness * softness + 12.0F * hidden;
        const float4 width = metal::sqrt(squared);
        const float4 part = metal::saturate(0.5F + safe_div(a - b, width, 0.5F * metal::sign(a - b)));
        const float4 level = part * part * (3.0F - 2.0F * part);
        const float4 rate = safe_div(6.0F * part * (1.0F - part), width);
        const float4 bend = metal::select(float4(0.0F), safe_div(6.0F - 12.0F * part, squared), part > 0.0F && part < 1.0F);
        return {level, rate, -rate, -bend, bend.xx, level * (1.0F - level) * safe_div(12.0F * hidden, squared)};
    }
    case field_operation_united:
        return {a + b - a * b, 1.0F - b, 1.0F - a, float4(-1.0F)};
    case field_operation_length: {
        const float4 length = metal::sqrt(a * a + b * b);
        const float4 inverse = safe_div(float4(1.0F), length);
        const float4 across = a * inverse;
        const float4 down = b * inverse;
        const float2 normal(down.x, across.x);
        return {length, across, down, -across * down * inverse, normal * normal * inverse.x};
    }
    case field_operation_heading: {
        const float4 turn = metal::precise::atan2(b, a) / math_tau;
        const float4 inverse = safe_div(float4(1.0F), a * a + b * b);
        const float4 across = a * inverse;
        const float4 down = b * inverse;
        const float bend = 2.0F * across.x * down.x / math_tau;
        return {metal::select(turn, turn + 1.0F, turn < 0.0F), -down / math_tau, across / math_tau, (down * down - across * across) / math_tau, float2(bend, -bend)};
    }
    }
}

template <typename Read>
[[gnu::always_inline]] inline auto field_combination::operator()(const Field_site, const Read read) const -> Field_sample {
    const Field_sample a = read.before(first).routed(first_lane);
    const Field_sample b = second != 0U ? read.before(second).routed(second_lane) : Field_sample(float4(other));
    const Field_sample veil = mask != 0U ? read.before(mask).routed(mask_lane) : Field_sample(float4(1.0F));
    return combined(a, b, veil, read.linked());
}

[[gnu::always_inline]] inline auto field_combination::combined(const Field_sample& a, const Field_sample& b, const Field_sample& veil, const bool linked) const -> Field_sample {
#pragma METAL fp math_mode(safe)
    const auto variance = [&](const float4 x, const float4 y) {
        const auto together = [&] {
            const float4 agreeing = a.slope[0] * b.slope[0] + a.slope[1] * b.slope[1];
            const float4 deviation = metal::sqrt(a.variance) * x + metal::sqrt(b.variance) * metal::select(y, -y, agreeing < 0.0F);
            return deviation * deviation;
        };
        return linked ? together() : a.variance * x * x + b.variance * y * y;
    };
    const float4 sloping = resolved_variance(a.slope - b.slope);
    const Joined_rates found = rates(a.value, b.value, variance(1.0F, -1.0F) + sloping);
    const float4 taken = share * veil.value;
    const float4 change = found.level - a.value;
    const float4 by_first = metal::mix(float4(1.0F), found.first, taken);
    const float4 by_second = taken * found.second;
    const float4 by_mask = share * change;
    const float4 mixed = taken * found.mixed;
    const auto spread = [&] { return variance(by_first, by_second) + (a.variance * mixed) * (b.variance * mixed); };
    const auto kept = [&] { return a.variance * (1.0F - taken) * (1.0F - taken) + metal::fdim(found.hidden, sloping * found.first * found.first) * taken * taken; };
    const auto together = [](const float2 left, const float2 right) {
        const auto product = Dual<2>::outer(left, right);
        return product + metal::transpose(product);
    };
    const float2 rise(a.slope[0].x, a.slope[1].x);
    const float2 climb(b.slope[0].x, b.slope[1].x);
    const float2 edge(veil.slope[0].x, veil.slope[1].x);
    const auto sloped = [&](const int side) { return by_first * a.slope[side] + by_second * b.slope[side] + by_mask * veil.slope[side]; };
    const float4 hidden = (operation == field_operation_above ? kept() : spread()) + veil.variance * by_mask * by_mask;
    const Field_sample joined(a.value + taken * change, metal::float2x4(sloped(0), sloped(1)), hidden);
    const auto curvature = a.curvature * by_first.x + b.curvature * by_second.x + veil.curvature * by_mask.x + Dual<2>::outer(rise, rise * (taken.x * found.bend.x))
                           + Dual<2>::outer(climb, climb * (taken.x * found.bend.y)) + together(rise, climb * mixed.x)
                           + together(edge, (rise * (found.first.x - 1.0F) + climb * found.second.x) * share);
    const auto slope_covariance = a.slope_covariance * by_first.x * by_first.x + b.slope_covariance * by_second.x * by_second.x + veil.slope_covariance * by_mask.x * by_mask.x
                                  + Dual<2>::outer(climb, climb * (a.variance.x * mixed.x * mixed.x)) + Dual<2>::outer(rise, rise * (b.variance.x * mixed.x * mixed.x));
    return with<&Field_sample::curvature, &Field_sample::slope_covariance>(joined, curvature, slope_covariance);
}

#endif
