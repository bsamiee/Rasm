#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "rows.h"
#ifdef __METAL_VERSION__
#include "filtered.h"
#include "graphics/shading/color/perceptual.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct field_knot {
    float at MEANING("Place on the field, by the measure of the response");
    packed_float4 value MEANING("Value of the control there, in its unit");
} field_knot;

ROWS(field_knot);

typedef enum __attribute__((enum_extensibility(closed))) field_blend : uint32_t {
    field_blend_smooth MEANING("Curve through the knots that never passes beyond two neighbors"),
    field_blend_linear,
    field_blend_step MEANING("Value of the last knot reached"),
    field_blend_pigment MEANING("Colors between two knots as their pigments mix"),
    field_blend_perceptual MEANING("Colors between two knots in even steps to the eye")
} field_blend;

typedef enum __attribute__((enum_extensibility(closed))) field_measure : uint32_t {
    field_measure_value MEANING("A knot stands at a value of the field, in its unit"),
    field_measure_area MEANING("A knot stands at the share of the surface where the field lies below it"),
    field_measure_piece MEANING("A knot stands at the share of the pieces whose value lies below it")
} field_measure;

typedef struct SLOT(response) field_response {
    field_knot_rows knots MEANING("Points of the answer by rising field value, none passing the field through and one a constant. Two at one value make a step");
    field_blend blend;
    field_measure measure;
#ifdef __METAL_VERSION__
    auto operator()(float level, float variance = 0.0F) const -> float4;
    auto operator()(Dual<2> field) const -> Dual<2>;
    auto lanes(Dual<2> field, float4 absent) const -> Dual_vector<4, 2>;
#endif
} field_response;

static_assert(sizeof(field_knot) == 20U && sizeof(field_knot_rows) == 16U && sizeof(field_response) == 24U && alignof(field_response) == 8U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Knots>
static inline auto answered(const Knots knots, const uint count, const field_blend blend, const float at, const float variance) -> Response<float4> {
#pragma METAL fp math_mode(safe)

    struct Knot {
        float at;
        float4 value;
    };

    struct Averaged {
        float4 level;
        float4 square;
        float4 rate;
        float4 steepness;
        float4 bend;
        float4 jump;
    };

    constexpr float outer_node = 0.7745966692F;
    constexpr float3 weights(5.0F / 18.0F, 8.0F / 18.0F, 5.0F / 18.0F);
    const uint last = metal::max(count, 1U) - 1U;
    const bool mixed = blend == field_blend_pigment;
    const bool even = blend == field_blend_perceptual;
    const bool converted = mixed || even;
    const auto shown = [&](const float4 held) {
        const auto pigment = [&] {
            const float3 seen = kubelka_munk_reflectance(metal::abs(held.rgb), float3(1.0F));
            return metal::select(seen, 1.0F / seen, held.rgb < 0.0F);
        };
        return converted ? float4(mixed ? pigment() : oklab_to_rgb(held.rgb), held.a) : held;
    };
    const auto mixable = [&](const float4 value) {
        const auto pigment = [&] { return metal::copysign(kubelka_munk_ratio(metal::min(value.rgb, 1.0F / metal::max(value.rgb, FLT_MIN))), 1.0F - value.rgb); };
        return converted ? float4(mixed ? pigment() : rgb_to_oklab(value.rgb), value.a) : value;
    };
    const auto knot = [&](const uint index) {
        const field_knot held = knots(metal::min(index, last));
        return Knot{held.at, mixable(float4(held.value))};
    };
    const float width = metal::max(metal::sqrt(12.0F * variance), 8.0F * FLT_EPSILON * metal::abs(at) + FLT_MIN);
    const float2 window = at + float2(-0.5F, 0.5F) * width;
    const Knot first = knot(0U);
    const Knot ending = knot(last);
    const float2 beyond = metal::saturate(float2(first.at - window.x, window.y - ending.at) / width);
    const float4 lowest = shown(first.value);
    const float4 highest = shown(ending.value);
    const Averaged ends{beyond.x * lowest + beyond.y * highest, beyond.x * lowest * lowest + beyond.y * highest * highest, 0.0F, 0.0F, 0.0F, 0.0F};
    const uint start = partition_point(0U, last, [&](const uint index) { return field_knot(knots(index + 1U)).at <= window.x; });
    const uint past = partition_point(start, last, [&](const uint index) { return field_knot(knots(index)).at <= window.y; });
    const Averaged total = fold(Steps<field_rows_limit>(past - start), ends, [&](const uint step, const Averaged held) {
        const uint index = start + step;
        const Knot from = knot(index);
        const Knot to = knot(index + 1U);
        const float span = to.at - from.at;
        const bool flat = blend == field_blend_step || span <= 0.0F;
        const float2 seen(metal::max(window.x, from.at), metal::min(window.y, to.at));
        const float share = metal::max(seen.y - seen.x, 0.0F) / width;
        const auto run = [&] {
            const float inverse = flat ? 0.0F : 1.0F / span;
            const float4 steepness = (to.value - from.value) * inverse;
            const auto joined = [&](const float reach, const float4 rise) {
                const float4 other = rise / reach;
                const float4 parabola = (steepness * reach + other * span) / (reach + span);
                return reach > 0.0F ? (metal::sign(steepness) + metal::sign(other)) * metal::min3(metal::abs(steepness), metal::abs(other), 0.5F * metal::abs(parabola)) : steepness;
            };
            const bool bent = blend == field_blend_smooth && !flat;
            const Knot before = knot(metal::max(index, 1U) - 1U);
            const Knot after = knot(index + 2U);
            const float4 entering = bent ? joined(from.at - before.at, from.value - before.value) : steepness;
            const float4 leaving = bent ? joined(after.at - to.at, after.value - to.value) : steepness;
            const float4 second = (3.0F * steepness - 2.0F * entering - leaving) * inverse;
            const float4 third = (entering + leaving - 2.0F * steepness) * (inverse * inverse);
            const float4 chord = (shown(to.value) - shown(from.value)) * inverse;
            const float middle = 0.5F * (seen.x + seen.y) - from.at;
            return unrolled<0, 3>(held, [&](const int node, const Averaged sum) {
                const float s = middle + float(node - 1) * (0.5F * outer_node) * (seen.y - seen.x);
                const float weight = share * weights[node];
                const float4 level = shown(from.value + s * (entering + s * (second + s * third)));
                const float4 rate = converted ? chord : entering + s * (2.0F * second + 3.0F * s * third);
                const float4 bend = converted ? float4(0.0F) : 2.0F * second + 6.0F * s * third;
                return Averaged{sum.level + weight * level, sum.square + weight * level * level, sum.rate + weight * rate, sum.steepness + weight * rate * rate, sum.bend + weight * bend, sum.jump};
            });
        };
        const Averaged covered = share > 0.0F ? run() : held;
        const bool stepped = flat && to.at > window.x && to.at <= window.y;
        return stepped ? with<&Averaged::jump>(covered, covered.jump + (shown(to.value) - shown(from.value)) / width) : covered;
    });
    return {total.level, total.rate + total.jump, total.bend, metal::fdim(total.square, total.level * total.level), metal::fdim(total.steepness, total.rate * total.rate)};
}

inline auto field_response::operator()(const float level, const float variance) const -> float4 {
    return knots.count == 0U ? float4(level) : answered([&](const uint index) { return knots.first[index]; }, knots.count, blend, level, variance).level;
}

inline auto field_response::operator()(const Dual<2> field) const -> Dual<2> { return knots.count == 0U ? field : lanes(field, 0.0F)[0]; }

inline auto field_response::lanes(const Dual<2> field, const float4 absent) const -> Dual_vector<4, 2> {
    const auto answer = [&] {
        const auto found = answered([&](const uint index) { return knots.first[index]; }, knots.count, blend, field.value, field.variance + metal::length_squared(field.slope) / 12.0F);
        return Dual_vector<4, 2>::made(
            [&](const int lane) { return Response<float>{found.level[lane], found.rate[lane], found.bend[lane], found.variance[lane], found.slope_variance[lane]}.applied(field); });
    };
    return knots.count == 0U ? Dual_vector<4, 2>::made([&](const int lane) { return Dual<2>(absent[lane]); }) : answer();
}

#endif
