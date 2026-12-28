#pragma once

#include "field.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "filtered.h"
#include "graphics/shading/numerics/dual.h"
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
    auto rates(float4 a, float4 b, float4 hidden) const -> struct Joined_rates;
#endif
} field_combination;

static_assert(sizeof(field_combination) == 52U && alignof(field_combination) == 4U && __builtin_offsetof(field_combination, share) == 44U);

#ifdef __METAL_VERSION__

struct Joined_rates {
    float4 level;
    float4 first;
    float4 second;
    float4 first_bend = 0.0F;
    float4 second_bend = 0.0F;
    float4 mixed = 0.0F;
    float4 hidden = 0.0F;
};

#endif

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

// --- [RAMPS]

MEANING("Share of its way a ramp stands at, once what follows past its ends has brought it back") static inline float field_repeat_passed(const field_repeat past, const float share) {
    switch (past) {
    case field_repeat_continued:
        return share;
    case field_repeat_held:
        return SCALAR(fmin)(SCALAR(fmax)(share, 0.0F), 1.0F);
    case field_repeat_repeated:
        return share - SCALAR(floor)(share);
    case field_repeat_mirrored:
        return 1.0F - SCALAR(fabs)(share - 2.0F * SCALAR(floor)(0.5F * share) - 1.0F);
    }
    return share;
}

MEANING("Length and share a ramp measures at a number, as along another field that is the same everywhere") static inline packed_float4 field_ramp_measured(const field_ramp ramp, const float level) {
    const float across = ramp.end.x - ramp.start.x;
    const float down = ramp.end.y - ramp.start.y;
    const float outward = ramp.end.z - ramp.start.z;
    const float whole = SCALAR(sqrt)(across * across + down * down + outward * outward);
    const float share = field_repeat_passed(ramp.past, whole > 0.0F ? level / whole : level >= 0.0F ? 1.0F : 0.0F);
    const packed_float4 found = {ramp.past == field_repeat_continued || whole <= 0.0F ? level : share * whole, share, 0.0F, 0.0F};
    return found;
}

// --- [COMBINATIONS]

MEANING("What two numbers make, a comparison turning and a least or a greatest rounding its corner over a width") static inline float field_combination_joined(
    const field_operation operation, const float first, const float second, const float width) {
    const float apart = SCALAR(fabs)(first - second);
    const float overlap = width > apart ? 1.0F - apart / width : 0.0F;
    const float corner = 0.25F * width * overlap * overlap;
    const float level = width > 0.0F ? SCALAR(fmin)(SCALAR(fmax)((first - second) / width + 0.5F, 0.0F), 1.0F) : first > second ? 1.0F : first < second ? 0.0F : 0.5F;
    const float turned = PRECISE(atan2)(second, first) / 6.2831853F;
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
        return SCALAR(fmin)(first, second) - corner;
    case field_operation_greatest:
        return SCALAR(fmax)(first, second) + corner;
    case field_operation_apart:
        return apart;
    case field_operation_above:
        return level * level * (3.0F - 2.0F * level);
    case field_operation_united:
        return first + second - first * second;
    case field_operation_length:
        return SCALAR(sqrt)(first * first + second * second);
    case field_operation_heading:
        return turned < 0.0F ? turned + 1.0F : turned;
    }
    return second;
}

#ifdef __METAL_VERSION__

// --- [NUMBERS]

template <typename Read>
[[gnu::always_inline]] inline auto field_value::operator()(const Field_site, const Read) const -> Field_sample {
    return Field_sample(float4(value));
}

template <typename Read>
[[gnu::always_inline]] inline auto field_time::operator()(const Field_site at, const Read read) const -> Field_sample {
    const Field_site now = read.timed(at, clock);
    const float4 found(field_time_moved(*this, now.time, now.shutter));
    return Field_sample(found, metal::float2x4(0.0F), float4(found.z * found.z / 12.0F, 0.0F, 0.0F, 0.0F));
}

// --- [RAMPS]

template <typename Read>
[[gnu::always_inline]] inline auto field_ramp::operator()(const Field_site at, const Read read) const -> Field_sample {
    struct Measured {
        Dual<2> level;
        float whole;
    };

    const float3 way = float3(end) - float3(start);
    const float reach = metal::length(way);
    const float3 heading = safe_normalize(way);
    const Dual_vector<3, 2> offset = place_duals(read.placed(at, basis)) - float3(start);
    const auto turned = [&] {
        const float2 axis = reach > 0.0F ? heading.xy : float2(1.0F, 0.0F);
        const Dual<2> found = turn(offset[0] * axis.x + offset[1] * axis.y, offset[1] * axis.x - offset[0] * axis.y);
        return found.value < 0.0F ? found + 1.0F : found;
    };
    const auto laid = [&]() -> Measured {
        switch (shape) {
        case field_ramp_shape_linear:
            return {dot(offset, heading), reach};
        case field_ramp_shape_radial:
            return {length(offset), reach};
        case field_ramp_shape_conic:
            return {turned(), 1.0F};
        }
    };
    const auto [level, whole] = along != 0U ? Measured{read.before(along).lane(field_lane_x), reach} : laid();
    const Dual<2> share = whole > 0.0F ? level / whole : Dual<2>(float(level.value >= 0.0F));
    const auto cycled = [&] {
        const bool mirrored = past == field_repeat_mirrored;
        const auto periods = mirrored ? share * 0.5F : share;
        const Blur blur = Blur::of(periods.slope, periods.variance);
        const auto seen = past == field_repeat_held ? ramp_form().averaged(periods.value, blur) : wave_form(mirrored ? 0.5F : 1.0F, 0.0F, mirrored ? 0.5F : 0.0F).averaged(periods.value, blur);
        return beyond_slope(seen.applied(periods));
    };
    const auto drawn = [&] {
        const Dual<2> passed = past == field_repeat_continued ? share : cycled();
        return Field_sample(past == field_repeat_continued || whole <= 0.0F ? level : passed * whole, passed);
    };
    const bool still = along != 0U && level.variance == 0.0F && metal::all(level.slope == 0.0F);
    return still ? Field_sample(float4(field_ramp_measured(*this, level.value))) : drawn();
}

// --- [COMBINATIONS]

inline auto field_combination::rates(const float4 a, const float4 b, const float4 hidden) const -> Joined_rates {
    const auto level = [&](const field_operation by, const float4 width = 0.0F) {
        return float4(field_combination_joined(by, a.x, b.x, width.x),
            field_combination_joined(by, a.y, b.y, width.y),
            field_combination_joined(by, a.z, b.z, width.z),
            field_combination_joined(by, a.w, b.w, width.w));
    };
    const auto cornered = [&](const field_operation by, const float side) {
        constexpr float normal_mean = 8.0F / M_PI_F;
        const float4 rounding = metal::sqrt(softness * softness + normal_mean * hidden);
        const float4 apart = side * (a - b);
        const float4 overlap = metal::select(float4(0.0F), metal::saturate(1.0F - safe_div(metal::abs(apart), rounding)), rounding > 0.0F);
        const float4 taken = metal::select(0.5F * overlap, 1.0F - 0.5F * overlap, apart < 0.0F);
        const float4 bend = -side * metal::select(float4(0.0F), safe_div(float4(0.5F), rounding), overlap > 0.0F);
        return Joined_rates{level(by, rounding), taken, 1.0F - taken, bend, bend, -bend};
    };
    const auto compared = [&] {
        const float4 width = metal::sqrt(softness * softness + 12.0F * hidden) + FLT_MIN;
        const float4 part = metal::saturate((a - b) / width + 0.5F);
        const float4 found = level(field_operation_above, width);
        const float4 rate = 6.0F * part * (1.0F - part) / width;
        const float4 bend = metal::select(float4(0.0F), (6.0F - 12.0F * part) / (width * width), part > 0.0F && part < 1.0F);
        return Joined_rates{found, rate, -rate, bend, bend, -bend, found * (1.0F - found) * (12.0F * hidden / (width * width))};
    };
    const auto divided = [&] {
        const float4 inverse = safe_div(float4(1.0F), b);
        const float4 found = level(field_operation_quotient);
        return Joined_rates{found, inverse, -found * inverse, float4(0.0F), 2.0F * found * inverse * inverse, -inverse * inverse};
    };
    const auto raised = [&] {
        const float4 base = metal::max(a, 0.0F);
        const float4 found = level(field_operation_power);
        const float4 rate = safe_div(b * found, base);
        const float4 growth = metal::select(float4(0.0F), metal::log(metal::max(base, FLT_MIN)), base > 0.0F);
        return Joined_rates{found, rate, found * growth, safe_div((b - 1.0F) * rate, base), found * growth * growth, safe_div(found * (1.0F + b * growth), base)};
    };
    const float4 power = a * a + b * b;
    const auto measured = [&] {
        const float4 found = level(field_operation_length);
        const float4 inverse = safe_div(float4(1.0F), found);
        const float4 across = a * inverse;
        const float4 down = b * inverse;
        return Joined_rates{found, across, down, down * down * inverse, across * across * inverse, -across * down * inverse};
    };
    const auto headed = [&] {
        const float4 inverse = safe_div(float4(1.0F), power);
        const float4 across = a * inverse;
        const float4 down = b * inverse;
        const float4 bend = 2.0F * across * down / math_tau;
        return Joined_rates{level(field_operation_heading), -down / math_tau, across / math_tau, bend, -bend, (down * down - across * across) / math_tau};
    };
    switch (operation) {
    case field_operation_over:
        return {level(operation), float4(0.0F), float4(1.0F)};
    case field_operation_sum:
        return {level(operation), float4(1.0F), float4(1.0F)};
    case field_operation_difference:
        return {level(operation), float4(1.0F), float4(-1.0F)};
    case field_operation_product:
        return {level(operation), b, a, float4(0.0F), float4(0.0F), float4(1.0F)};
    case field_operation_quotient:
        return divided();
    case field_operation_power:
        return raised();
    case field_operation_least:
        return cornered(operation, 1.0F);
    case field_operation_greatest:
        return cornered(operation, -1.0F);
    case field_operation_apart:
        return {level(operation), metal::sign(a - b), metal::sign(b - a)};
    case field_operation_above:
        return compared();
    case field_operation_united:
        return {level(operation), 1.0F - b, 1.0F - a, float4(0.0F), float4(0.0F), float4(-1.0F)};
    case field_operation_length:
        return measured();
    case field_operation_heading:
        return headed();
    }
}

template <typename Read>
[[gnu::always_inline]] inline auto field_combination::operator()(const Field_site, const Read read) const -> Field_sample {
    const Field_sample a = read.before(first).routed(first_lane);
    const Field_sample b = second != 0U ? read.before(second).routed(second_lane) : Field_sample(float4(other));
    const Field_sample veil = mask != 0U ? read.before(mask).routed(mask_lane) : Field_sample(float4(1.0F));
    const float4 agreeing = a.slope[0] * b.slope[0] + a.slope[1] * b.slope[1];
    const float4 shared = read.linked() ? metal::select(float4(1.0F), float4(-1.0F), agreeing < 0.0F) * metal::sqrt(a.variance * b.variance) : float4(0.0F);
    const auto steps = a.slope - b.slope;
    const float4 sloping = (steps[0] * steps[0] + steps[1] * steps[1]) / 12.0F;
    const float4 apart = a.variance + b.variance - 2.0F * shared + sloping;
    const Joined_rates found = rates(a.value, b.value, metal::max(apart, 0.0F));
    const float4 taken = share * veil.value;
    const float4 change = found.level - a.value;
    const float4 by_first = metal::mix(float4(1.0F), found.first, taken);
    const float4 by_second = taken * found.second;
    const float4 by_mask = share * change;
    const float4 first_bend = taken * found.first_bend;
    const float4 second_bend = taken * found.second_bend;
    const float4 mixed = taken * found.mixed;
    const bool measured = operation == field_operation_above;
    const float4 spread = metal::max(by_first * by_first * a.variance + by_second * by_second * b.variance + 2.0F * by_first * by_second * shared, 0.0F) + mixed * mixed * a.variance * b.variance;
    const float4 kept = (1.0F - taken) * (1.0F - taken) * a.variance + taken * taken * metal::fdim(found.hidden, found.first * found.first * sloping);
    const auto together = [](const float2 left, const float2 right) {
        const auto product = Dual<2>::outer(left, right);
        return product + metal::transpose(product);
    };
    const float2 rise(a.slope[0].x, a.slope[1].x);
    const float2 climb(b.slope[0].x, b.slope[1].x);
    const float2 edge(veil.slope[0].x, veil.slope[1].x);
    const auto sloped = [&](const int side) { return by_first * a.slope[side] + by_second * b.slope[side] + by_mask * veil.slope[side]; };
    const Field_sample joined(a.value + taken * change, metal::float2x4(sloped(0), sloped(1)), (measured ? kept : spread) + by_mask * by_mask * veil.variance);
    const auto curvature = a.curvature * by_first.x + b.curvature * by_second.x + veil.curvature * by_mask.x + Dual<2>::outer(rise, rise * first_bend.x) + Dual<2>::outer(climb, climb * second_bend.x)
                           + together(rise, climb * mixed.x) + together(edge, (rise * (found.first.x - 1.0F) + climb * found.second.x) * share);
    const auto slope_covariance = a.slope_covariance * (by_first.x * by_first.x) + b.slope_covariance * (by_second.x * by_second.x) + veil.slope_covariance * (by_mask.x * by_mask.x)
                                  + Dual<2>::outer(climb, climb * (mixed.x * mixed.x * a.variance.x)) + Dual<2>::outer(rise, rise * (mixed.x * mixed.x * b.variance.x));
    return with<&Field_sample::curvature, &Field_sample::slope_covariance>(joined, curvature, slope_covariance);
}

#endif
