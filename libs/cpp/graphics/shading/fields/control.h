#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "field.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "filtered.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [RESPONSES]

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

// --- [CONTROLS]

typedef enum __attribute__((enum_extensibility(closed))) field_reach : uint32_t {
    field_reach_texel,
    field_reach_piece MEANING("Once for a whole piece, at its middle and over its size, and once for the whole surface where there are none"),
    field_reach_element MEANING("Once for each element of a scatter, at its place"),
    field_reach_strand MEANING("Along a strand, by the distance from its start"),
    field_reach_surface MEANING("Once for the whole surface, at its middle and over its size, as a material reads a pattern that runs on across every piece. An object is read at its origin")
} field_reach;

typedef struct field_control {
    field_response response;
    uint32_t field MEANING("Field followed, counted from 1");
    field_lane lane;
    field_reach reach;
    uint32_t offset MEANING("Place of the control in its record, or in the row that holds it");
    uint32_t lanes;
    parameter_scalar scalar;
    uint32_t rows MEANING("Place in the record of the list the control lies in, counted from 1, 0 for the record itself");
    uint32_t row;
    float least MEANING("Lower limit of the answer in the unit of the control. Equal limits leave it unrestricted");
    float most MEANING("Upper limit of the answer in the unit of the control");
#ifdef __METAL_VERSION__
    template <typename Knots>
    auto operator()(Field_sample followed, Knots knots, float moved = 0.0F) const -> float4;
    template <typename Knots>
    auto hidden(Field_sample followed, Knots knots) const -> float;

    auto bounded(const float4 answer) const -> float4 { return least < most ? metal::clamp(answer, least, most) : answer; }

    auto store(float4 answer, thread uchar* record) const -> void;
#endif
} field_control;

static_assert(sizeof(field_control) == 64U && alignof(field_control) == 8U && __builtin_offsetof(field_control, offset) == 36U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RESPONSES]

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
    const auto shown = [&](const float4 held) { return even ? float4(oklab_to_rgb(held.rgb), held.a) : held; };
    const auto mixable = [&](const float4 value) { return even ? float4(rgb_to_oklab(value.rgb), value.a) : value; };
    const auto knot = [&](const uint index) {
        const field_knot held = knots(metal::min(index, last));
        return Knot{held.at, mixable(float4(held.value))};
    };
    const float radius = metal::max(metal::sqrt(3.0F * variance), 4.0F * FLT_EPSILON * metal::abs(at) + FLT_MIN);
    const float2 window = metal::clamp(float2(at - radius, at + radius), -FLT_MAX, FLT_MAX);
    const float width = window.y - window.x;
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
                const float4 interpolated = shown(from.value + s * (entering + s * (second + s * third)));
                const auto stirred = [&] { return float4(pigment_mix(from.value.rgb, to.value.rgb, s * inverse), interpolated.a); };
                const float4 level = mixed ? stirred() : interpolated;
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

[[gnu::always_inline]] inline auto field_response::lanes(const Dual<2> field, const float4 absent) const -> Dual_vector<4, 2> {
    const auto answer = [&]() __attribute__((always_inline)) {
        const auto found = answered([&](const uint index) { return knots.first[index]; }, knots.count, blend, field.value, field.variance + metal::length_squared(field.slope) / 12.0F);
        return Dual_vector<4, 2>::made(
            [&](const int lane) { return Response<float>{found.level[lane], found.rate[lane], found.bend[lane], found.variance[lane], found.slope_variance[lane]}.applied(field); });
    };
    return knots.count == 0U ? Dual_vector<4, 2>::made([&](const int lane) { return Dual<2>(absent[lane]); }) : answer();
}

// --- [CONTROLS]

template <typename Knots>
inline auto field_control::operator()(const Field_sample followed, const Knots knots, const float moved) const -> float4 {
    const auto answer = [&](const field_lane named) {
        const Dual<2> level = followed.lane(named);
        const uint count = response.knots.count;
        const float at = level.value + moved;
        return count == 0U ? float4(at) : answered(knots, count, response.blend, at, level.variance + metal::length_squared(level.slope) / 12.0F).level;
    };
    return bounded(lane == field_lane_each ? float4(answer(field_lane_x).x, answer(field_lane_y).y, answer(field_lane_z).z, answer(field_lane_w).w) : answer(lane));
}

template <typename Knots>
inline auto field_control::hidden(const Field_sample followed, const Knots knots) const -> float {
    const Dual<2> level = followed.lane(lane == field_lane_each ? field_lane_x : lane);
    const float spread = level.variance + metal::length_squared(level.slope) / 12.0F;
    return response.knots.count == 0U ? spread : answered(knots, response.knots.count, response.blend, level.value, spread).variance.x;
}

inline auto field_control::store(const float4 answer, thread uchar* const record) const -> void {
    const auto words = [&]() -> uint4 {
        switch (scalar) {
        case parameter_scalar_float32:
            return as_type<uint4>(answer);
        case parameter_scalar_int32:
            return as_type<uint4>(int4(metal::rint(answer)));
        case parameter_scalar_uint32:
        case parameter_scalar_uint16:
        case parameter_scalar_uint8:
            return uint4(metal::rint(answer));
        case parameter_scalar_float16:
            return uint4(as_type<ushort4>(half4(answer)));
        }
    }();
    const uint size = parameter_scalar_size(scalar);
    each(Steps<4U>(lanes), [&](const uint index) {
        const auto word = as_type<uchar4>(words[index]);
        each(Steps<sizeof(uint)>(size), [&](const uint part) { record[offset + index * size + part] = word[part]; });
    });
}

#endif
