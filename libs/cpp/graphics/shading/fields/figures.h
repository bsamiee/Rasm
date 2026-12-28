#pragma once

#include "field.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "rows.h"
#include "signed_distance.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SHAPES]

typedef struct field_figure {
    metal_field_instruction_parameters shape MEANING("A shape in a frame of its own, or in a list with joins of its own, how the shapes before it join");
    float carried PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Number it brings along, as the height, color or opacity of what it cuts out. Figures that run together mix theirs")
        USUAL(0.0F, 1.0F) SUBJECT(pattern);
} field_figure;

ROWS(field_figure);

typedef struct LANES("distance", "carried", "width", "covered") field_shape {
    field_figure_rows figures;
    field_placement place SUBJECT(pattern);
    float joined PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Distance apart at which two figures of a plain list still run together, in any order, 0 to keep their corners") SUBJECT(pattern);
    uint32_t depth PARAMETER(parameter_unit_one, 0, metal_field_limit_stack, "Shapes its own joins hold at once, 0 for a plain list that takes in every figure");
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} field_shape;

static_assert(sizeof(field_figure) == 64U && alignof(field_figure) == 4U);
static_assert(sizeof(field_shape) == 56U && alignof(field_shape) == 8U && __builtin_offsetof(field_shape, joined) == 44U);

// --- [TOUCHES]

typedef struct field_touch {
    packed_float3 place PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Where it lands, in the lengths of the basis of its list");
    float began PARAMETER(parameter_unit_second, -INFINITY, INFINITY, "Moment it lands");
    float ended PARAMETER(parameter_unit_second, -INFINITY, INFINITY, "Moment it lifts, infinite while it rests");
    float strength PARAMETER(parameter_unit_one, 0.0F, INFINITY, "How hard it lands, 1 for a plain tap") USUAL(0.0F, 2.0F);
} field_touch;

ROWS(field_touch);

typedef struct LANES("ring", "glow", "distance", "seconds") field_touches {
    field_touch_rows touches MEANING("Fingers, drops, steps or blows, in any order");
    field_basis basis;
    uint32_t clock FIELD("Field whose seconds they are timed by, counted from 1, 0 for the time of the picture");
    float speed PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Length a ring travels a second, 0 to answer everywhere at once") SUBJECT(motion);
    float wavelength PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Distance from crest to crest, 0 for one swell without rings") SUBJECT(pattern);
    float attack PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time a place takes to rise once the front reaches it") USUAL(0.0F, 1.0F) SUBJECT(motion);
    float decay PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time in which it then falls to a third") USUAL(0.05F, 3.0F) SUBJECT(motion);
    float fading PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Distance over which a ring falls to a third on its way, 0 to keep its height") SUBJECT(pattern);
    float glow PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Radius of the light around a resting touch") SUBJECT(light);
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} field_touches;

static_assert(sizeof(field_touch) == 24U && alignof(field_touch) == 4U);
static_assert(sizeof(field_touches) == 48U && alignof(field_touches) == 8U && __builtin_offsetof(field_touches, speed) == 24U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SHAPES]

template <typename Read>
[[gnu::always_inline]] inline auto field_shape::operator()(const Field_site at, const Read read) const -> Field_sample {
    const auto offset = place_duals(place(read.placed(at, place.basis)));
    const Steps<metal_field_limit_instructions> count(figures.count);
    const auto rows = read.rows(figures);
    const auto seen = [](const Dual<2>& distance, const Shape_contour contour, const Dual<2>& carried) { return Field_sample(distance, carried, Dual<2>(contour.width), Dual<2>(contour.area())); };
    const auto programmed = [&]<typename Slots>(const Slots) __attribute__((always_inline)) {
        const auto held = fold(count, Shape_stack<Dual<2>, Slots, Dual<2>>{}, [&](const uint index, const Shape_stack<Dual<2>, Slots, Dual<2>> stack) __attribute__((always_inline)) {
            return stack.after(rows[index].shape, offset[0], offset[1], No_pictures{}, Dual<2>(rows[index].carried));
        });
        return seen(held.samples[0].distance, Shape_contour::of(held.samples[0]), held.carried[0]);
    };
    const auto listed = [&] {
        const auto found = fold(count, Shape_join<Dual<2>>{joined, Dual<2>()}, [&](const uint index, const Shape_join<Dual<2>> held) __attribute__((always_inline)) {
            const auto drawn = Shape_stack<Dual<2>, metal::make_integer_sequence<ushort, 2>>{}.after(rows[index].shape, offset[0], offset[1]).samples[0];
            return held.joined(Shape_contour::of(drawn), Dual<2>(rows[index].carried));
        });
        const Shape_contour contour = found.contour();
        return seen(Dual<2>(contour.distance, contour.slope), contour, found.mixed());
    };
    const auto drawn = [&] {
        return depth == 0U && figures.count > 1U ? listed()
               : depth <= 2U                     ? programmed(metal::make_integer_sequence<ushort, 2>{})
                                                 : programmed(metal::make_integer_sequence<ushort, metal_field_limit_stack>{});
    };
    return figures.count != 0U ? drawn() : Field_sample(float4(INFINITY, 0.0F, 0.0F, 0.0F));
}

// --- [TOUCHES]

template <typename Read>
[[gnu::always_inline]] inline auto field_touches::operator()(const Field_site at, const Read read) const -> Field_sample {
    struct Answered_touches {
        Dual<2> ring;
        Dual<2> light;
        Dual<2> nearest;
        float since;
    };

    const Field_site now = read.timed(at, clock);
    const auto offset = place_duals(read.placed(at, basis));
    const auto rows = read.rows(touches);
    const auto fallen = [](const Dual<2> passed, const float length_there) { return length_there > 0.0F ? exp(-passed / length_there) : Dual<2>(1.0F); };
    const auto answered = [&](const uint index, const Answered_touches held) {
        const field_touch touch = rows[index];
        const Dual<2> distance = length(offset - float3(touch.place));
        const float elapsed = now.time - touch.began;
        const auto spread = [&] {
            const Dual<2> since = speed > 0.0F ? elapsed - distance / speed : Dual<2>(elapsed);
            const float rising = metal::max(attack, metal::length(since.slope));
            const Dual<2> risen = rising > 0.0F ? smoothstep(0.0F, rising, since) : Dual<2>(1.0F);
            const Dual<2> lasting = max(since - attack, 0.0F);
            const auto waved = [&] {
                const Dual<2> turns = since * (speed / wavelength);
                const float2 seen = metal::max(sinc(turns.slope), 0.0F);
                const float angle = 2.0F * turns.value;
                const float kept = seen.x * seen.y;
                const float sine = metal::sinpi(angle);
                const Dual<2> wave = turns.mapped(kept * sine, kept * math_tau * metal::cospi(angle), -kept * math_tau * math_tau * sine);
                return beyond_slope(with<&Dual<2>::variance>(wave, 0.5F * (1.0F - kept * kept)));
            };
            const Dual<2> wave = wavelength > 0.0F && speed > 0.0F ? waved() : Dual<2>(1.0F);
            return since.value > 0.0F ? risen * fallen(lasting, decay) * fallen(distance, fading) * wave * touch.strength : Dual<2>();
        };
        const auto lit = [&] {
            const float up = attack > 0.0F ? metal::smoothstep(0.0F, attack, elapsed) : 1.0F;
            const float lifted = metal::max(now.time - touch.ended, 0.0F);
            const float left = lifted > 0.0F ? (decay > 0.0F ? metal::exp(-lifted / decay) : 0.0F) : 1.0F;
            const Dual<2> near = max(1.0F - squared(distance / glow), 0.0F);
            return near * near * (up * left * touch.strength);
        };
        const Dual<2> light = glow > 0.0F && distance.value < glow ? max(held.light, lit()) : held.light;
        const bool closer = distance.value < held.nearest.value;
        return elapsed >= 0.0F ? Answered_touches{held.ring + spread(), light, select(held.nearest, distance, closer), metal::select(held.since, elapsed, closer)} : held;
    };
    const Answered_touches found = fold(Steps<field_rows_limit>(touches.count), Answered_touches{Dual<2>(), Dual<2>(), Dual<2>(INFINITY), INFINITY}, answered);
    return Field_sample(found.ring, found.light, found.nearest, Dual<2>(found.since));
}

#endif
