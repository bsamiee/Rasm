#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"

#include "field.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"

#include "filtered.h"
#elifdef __cplusplus
#include <bit>
#include <cstddef>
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
    auto answered(float at, float variance) const -> Response<float4>;
    auto operator()(float level, float variance = 0.0F) const -> float4;
    auto operator()(Dual<2> field) const -> Dual<2>;
    auto lanes(Dual<2> field, float4 absent) const -> Dual_vector<4, 2>;
#endif
} field_response;

static_assert(sizeof(field_knot) == 20U && sizeof(field_knot_rows) == 16U && sizeof(field_response) == 24U && alignof(field_response) == 8U);

// --- [CONTROLS]

typedef enum __attribute__((enum_extensibility(closed))) field_reach : uint16_t {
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
    uint16_t lanes MEANING("Number of consecutive scalars to write, from 1 to 4");
    uint32_t offset MEANING("Place of the control in its record, or in the row that holds it");
    uint32_t mask
        MEANING("Allowed bits of a combined choice, 0 for an ordinary number. A nonzero mask requires ordered inclusive limits that are whole submasks exact in the scalar, uint32_t and float");
    parameter_scalar scalar;
    uint32_t rows MEANING("Place in the record of the list the control lies in, counted from 1, 0 for the record itself");
    uint32_t row;
    float least MEANING("Lower limit of the answer in the unit of the control. Equal limits force that choice when masked and leave an ordinary number unrestricted");
    float most MEANING("Upper limit of the answer in the unit of the control");
#ifdef __METAL_VERSION__
    auto operator()(const Field_sample& followed, float moved = 0.0F) const -> float4;
    auto hidden(const Field_sample& followed) const -> float;
    auto bounded(float4 answer) const -> float4;
    auto store(float4 answer, thread uchar* record) const -> void;
#elifdef __cplusplus
    auto end() const -> std::size_t { return offset + std::size_t{lanes} * parameter_scalar_size(scalar); }
#endif
} field_control;

static_assert(sizeof(field_control) == 64U && alignof(field_control) == 8U && __builtin_offsetof(field_control, field) == 24U && __builtin_offsetof(field_control, lanes) == 34U);
static_assert(__builtin_offsetof(field_control, mask) == 40U && __builtin_offsetof(field_control, row) == 52U && __builtin_offsetof(field_control, most) == 60U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#if defined(__cplusplus) || defined(__METAL_VERSION__)

// --- [COMBINED_CHOICES]

METAL_INLINE uint32_t submask_width(const uint32_t value) {
#ifdef __METAL_VERSION__
    return 32U - metal::clz(value);
#else
    return static_cast<uint32_t>(std::bit_width(value));
#endif
}

METAL_INLINE uint32_t submask_kept(const uint32_t value, const uint32_t precision) {
    const uint32_t width = submask_width(value);
    return ~0U << (width > precision ? width - precision : 0U);
}

METAL_INLINE uint32_t submask_below(const uint32_t mask, const uint32_t value, const uint32_t precision) {
    const uint32_t width = submask_width(value & ~mask);
    const uint32_t found = width == 0U ? value : mask & (value | ((1U << (width - 1U)) - 1U));
    return found & submask_kept(found, precision);
}

METAL_INLINE uint32_t submask_above(const uint32_t mask, const uint32_t value, const uint32_t precision) {
    const uint32_t choices = mask & submask_kept(value, precision);
    return value > choices ? 0U : choices - submask_below(choices, choices - value, 32U);
}

MEANING("Allowed choice nearest an answer, the even one of two as near") METAL_INLINE float combined_answer(const float answer, const field_control& control) {
#ifdef __METAL_VERSION__
#pragma METAL fp math_mode(safe)
#endif
    const auto nearest = [&] {
        const uint32_t precision = control.scalar == parameter_scalar_float16 ? 11U : 24U;
        const uint32_t whole = static_cast<uint32_t>(answer);
        const float fraction = answer - static_cast<float>(whole);
        const uint32_t below = submask_below(control.mask, whole, precision);
        const uint32_t above = submask_above(control.mask, whole + static_cast<uint32_t>(fraction > 0.0F), precision);
        const uint32_t gap = above - below;
        const uint32_t middle = below + gap / 2U;
        const float half_gap = 0.5F * static_cast<float>(gap & 1U);
        const bool higher = fraction > half_gap || (fraction >= half_gap && (below & ~above & 1U) != 0U);
        return static_cast<float>(whole > middle || (whole == middle && higher) ? above : below);
    };
    return !(answer > control.least) ? control.least : answer >= control.most ? control.most : nearest();
}

#endif

#ifdef __METAL_VERSION__

// --- [RESPONSES]

inline auto field_response::answered(const float at, const float variance) const -> Response<float4> {
    const auto averaged = [&](const uint last) __attribute__((always_inline)) -> Response<float4> {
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
        const bool mixed = blend == field_blend_pigment;
        const bool even = blend == field_blend_perceptual;
        const bool converted = mixed || even;
        const auto shown = [&](const float4 held) { return even ? float4(oklab_to_rgb(held.rgb), held.a) : held; };
        const auto mixable = [&](const float4 value) { return even ? float4(rgb_to_oklab(value.rgb), value.a) : value; };
        const auto knot = [&](const uint index) {
            const field_knot held = knots.first[metal::min(index, last)];
            return Knot{held.at, mixable(float4(held.value))};
        };
        const float radius = metal::max(metal::sqrt(3.0F * variance), 4.0F * FLT_EPSILON * metal::abs(at) + FLT_MIN);
        const float2 window = metal::clamp(float2(at - radius, at + radius), -FLT_MAX, FLT_MAX);
        const float width = window.y - window.x;
        const field_knot first = knots.first[0U];
        const field_knot ending = knots.first[last];
        const float2 beyond = metal::saturate(float2(first.at - window.x, window.y - ending.at) / width);
        const float4 lowest(first.value);
        const float4 highest(ending.value);
        const Averaged ends{beyond.x * lowest + beyond.y * highest, beyond.x * lowest * lowest + beyond.y * highest * highest, 0.0F, 0.0F, 0.0F, 0.0F};
        const uint start = partition_point(0U, last, [&](const uint index) { return knots.first[index + 1U].at <= window.x; });
        const uint past = partition_point(start, last, [&](const uint index) { return knots.first[index].at <= window.y; });
        const Averaged total = fold(Steps<field_rows_limit>(past - start), ends, [&](const uint step, const Averaged held) {
            const uint index = start + step;
            const Knot from = knot(index);
            const Knot to = knot(index + 1U);
            const float span = to.at - from.at;
            const float2 seen(metal::max(window.x, from.at), metal::min(window.y, to.at));
            const float share = metal::max(seen.y - seen.x, 0.0F) / width;
            const auto stepped = [&] {
                const float4 level = shown(from.value);
                const float4 jump = to.at > window.x && to.at <= window.y ? (shown(to.value) - level) / width : float4(0.0F);
                return Averaged{held.level + share * level, held.square + share * level * level, held.rate, held.steepness, held.bend, held.jump + jump};
            };
            const auto run = [&] {
                const float inverse = 1.0F / span;
                const float4 rise = to.value - from.value;
                const auto joined = [&](const Knot left, const Knot right) {
                    const float reach = right.at - left.at;
                    const auto tangent = [&] {
                        const float scale = span / reach;
                        const float4 delta = right.value - left.value;
                        const float4 magnitude = metal::abs(rise);
                        const float4 other = metal::abs(delta) * scale;
                        const float weight = 1.0F / (1.0F + scale);
                        const float4 half_rate = 0.5F * (other * (1.0F - weight) + magnitude * weight);
                        const float4 limit = metal::select(magnitude, metal::min3(magnitude, other, half_rate), metal::isfinite(other));
                        return metal::select(float4(0.0F), metal::copysign(2.0F * limit, rise), metal::sign(rise) == metal::sign(delta)) - rise;
                    };
                    return reach > 0.0F ? tangent() : float4(0.0F);
                };
                const bool bent = blend == field_blend_smooth;
                const float4 entering = bent ? joined(knot(metal::subsat(index, 1U)), from) : float4(0.0F);
                const float4 leaving = bent ? joined(to, knot(index + 2U)) : float4(0.0F);
                const float4 first_rate = rise + entering;
                const float4 third = entering + leaving;
                const float4 second = -entering - third;
                const float4 chord = converted ? (shown(to.value) - shown(from.value)) * inverse : float4(0.0F);
                return unrolled<0, 3>(held, [&](const int node, const Averaged sum) {
                    const float s = ((seen.x - from.at) + (0.5F + float(node - 1) * (0.5F * outer_node)) * (seen.y - seen.x)) * inverse;
                    const float weight = share * weights[node];
                    const float4 interpolated = shown((1.0F - s) * from.value + s * to.value + s * (1.0F - s) * (entering - s * third));
                    const auto stirred = [&] { return float4(pigment_mix(from.value.rgb, to.value.rgb, s), interpolated.a); };
                    const float4 level = mixed ? stirred() : interpolated;
                    const float4 rate = converted ? chord : (first_rate + s * (2.0F * second + 3.0F * s * third)) * inverse;
                    const float4 bend = (2.0F * second + 6.0F * s * third) * inverse * inverse;
                    return Averaged{
                        sum.level + weight * level, sum.square + weight * level * level, sum.rate + weight * rate, sum.steepness + weight * rate * rate, sum.bend + weight * bend, sum.jump
                    };
                });
            };
            return blend == field_blend_step || span <= 0.0F ? stepped() : share > 0.0F ? run() : held;
        });
        return {total.level, total.rate + total.jump, total.bend, metal::fdim(total.square, total.level * total.level), metal::fdim(total.steepness, total.rate * total.rate)};
    };
    return knots.count == 0U ? Response<float4>{at, 1.0F, 0.0F, variance, 0.0F} : knots.count == 1U ? Response<float4>{float4(knots.first->value), 0.0F, 0.0F, 0.0F, 0.0F} : averaged(knots.count - 1U);
}

inline auto field_response::operator()(const float level, const float variance) const -> float4 { return answered(level, variance).level; }

inline auto field_response::operator()(const Dual<2> field) const -> Dual<2> { return knots.count == 0U ? field : lanes(field, 0.0F)[0]; }

[[gnu::always_inline]] inline auto field_response::lanes(const Dual<2> field, const float4 absent) const -> Dual_vector<4, 2> {
    const auto answer = [&]() __attribute__((always_inline)) {
        const auto found = answered(field.value, field.pixel_variance());
        return Dual_vector<4, 2>::made(
            [&](const int lane) { return Response<float>{found.level[lane], found.rate[lane], found.bend[lane], found.variance[lane], found.slope_variance[lane]}.applied(field); });
    };
    return knots.count == 0U ? Dual_vector<4, 2>::made([&](const int lane) { return Dual<2>(absent[lane]); }) : answer();
}

// --- [CONTROLS]

inline auto field_control::bounded(const float4 answer) const -> float4 {
    const auto chosen = [&](const int index) { return uint(index) < lanes ? combined_answer(answer[index], *this) : 0.0F; };
    return mask != 0U ? lanes_of<4, float>(chosen) : least < most ? metal::clamp(answer, least, most) : answer;
}

inline auto field_control::operator()(const Field_sample& followed, const float moved) const -> float4 {
    const Field_sample source = followed.routed(lane);
    const float4 levels = source.value + moved;
    const auto mapped = [&] {
        const float4 spread = source.variance + resolved_variance(source.slope);
        const auto at = [&](const int index) { return uint(index) < lanes ? response(levels[index], spread[index])[index] : 0.0F; };
        return lane == field_lane_each && lanes > 1U ? lanes_of<4, float>(at) : response(levels.x, spread.x);
    };
    return bounded(response.knots.count == 0U ? levels : mapped());
}

inline auto field_control::hidden(const Field_sample& followed) const -> float {
    const Dual<2> level = followed.lane(lane == field_lane_each ? field_lane_x : lane);
    return response.answered(level.value, level.pixel_variance()).variance.x;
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
    each(Steps<4U>(uint(lanes)), [&](const uint index) {
        const auto word = as_type<uchar4>(words[index]);
        each(Steps<sizeof(uint)>(size), [&](const uint part) { record[offset + index * size + part] = word[part]; });
    });
}

#endif
