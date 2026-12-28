#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "placement.h"
#include "rows.h"
#include "signed_distance.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "sample.h"
#include "site.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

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

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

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

#endif
