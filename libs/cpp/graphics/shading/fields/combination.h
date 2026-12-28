#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "sample.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "site.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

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
    field_operation_united MEANING("Share that either covers, of two shares that fall independently")
} field_operation;

typedef struct field_combination {
    field_operation operation SUBJECT(pattern);
    uint32_t first FIELD("Field it starts from, counted from 1");
    uint32_t second FIELD("Field joined to it, counted from 1, 0 for the plain value below");
    uint32_t mask FIELD("Field from 0 to 1 that says where the answer holds, counted from 1, 0 for everywhere");
    field_lane first_lane;
    field_lane second_lane;
    field_lane mask_lane;
    packed_float4 other MEANING("Value taken where the second names no field, a single number in all four lanes");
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

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto field_combination::rates(const float4 a, const float4 b, const float4 hidden) const -> Joined_rates {
    const auto cornered = [&](const float side) {
        const float4 apart = side * (a - b);
        const float4 overlap = softness > 0.0F ? metal::saturate(1.0F - metal::abs(apart) / softness) : float4(0.0F);
        const float4 taken = metal::select(0.5F * overlap, 1.0F - 0.5F * overlap, apart < 0.0F);
        const float4 bend = -side * metal::select(float4(0.0F), float4(safe_div(0.5F, softness)), overlap > 0.0F);
        return Joined_rates{side * (metal::min(side * a, side * b) - 0.25F * softness * overlap * overlap), taken, 1.0F - taken, bend, bend, -bend};
    };
    const auto compared = [&] {
        const float4 width = metal::sqrt(softness * softness + 12.0F * hidden) + FLT_MIN;
        const float4 part = metal::saturate((a - b) / width + 0.5F);
        const float4 level = part * part * (3.0F - 2.0F * part);
        const float4 rate = 6.0F * part * (1.0F - part) / width;
        const float4 bend = metal::select(float4(0.0F), (6.0F - 12.0F * part) / (width * width), part > 0.0F && part < 1.0F);
        return Joined_rates{level, rate, -rate, bend, bend, -bend, level * (1.0F - level) * (12.0F * hidden / (width * width))};
    };
    const auto divided = [&] {
        const float4 inverse = safe_div(float4(1.0F), b);
        const float4 level = a * inverse;
        return Joined_rates{level, inverse, -level * inverse, float4(0.0F), 2.0F * level * inverse * inverse, -inverse * inverse};
    };
    const auto raised = [&] {
        const float4 base = metal::max(a, 0.0F);
        const float4 level = metal::powr(base, b);
        const float4 rate = safe_div(b * level, base);
        const float4 growth = metal::select(float4(0.0F), metal::log(metal::max(base, FLT_MIN)), base > 0.0F);
        return Joined_rates{level, rate, level * growth, safe_div((b - 1.0F) * rate, base), level * growth * growth, safe_div(level * (1.0F + b * growth), base)};
    };
    switch (operation) {
    case field_operation_over:
        return {b, float4(0.0F), float4(1.0F)};
    case field_operation_sum:
        return {a + b, float4(1.0F), float4(1.0F)};
    case field_operation_difference:
        return {a - b, float4(1.0F), float4(-1.0F)};
    case field_operation_product:
        return {a * b, b, a, float4(0.0F), float4(0.0F), float4(1.0F)};
    case field_operation_quotient:
        return divided();
    case field_operation_power:
        return raised();
    case field_operation_least:
        return cornered(1.0F);
    case field_operation_greatest:
        return cornered(-1.0F);
    case field_operation_apart:
        return {metal::abs(a - b), metal::sign(a - b), metal::sign(b - a)};
    case field_operation_above:
        return compared();
    case field_operation_united:
        return {a + b - a * b, 1.0F - b, 1.0F - a, float4(0.0F), float4(0.0F), float4(-1.0F)};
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
