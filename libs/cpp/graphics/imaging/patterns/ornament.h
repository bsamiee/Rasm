#pragma once

#include "graphics/shading/fields/ornament.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/dual.h"
#else
#include <stddef.h>

#include "graphics/imaging/masks/selection.h"
#include "graphics/scheduling/plan.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_ornament_color : uint32_t {
    imaging_ornament_color_strap MEANING("Straps, or the lines between pieces"),
    imaging_ornament_color_ground MEANING("Pieces between them"),
    imaging_ornament_color_other_ground MEANING("Color a piece turns to by its kind or its draw")
} imaging_ornament_color;

typedef struct imaging_ornament_picture {
    metal_packed_float3x2 frame MEANING("Pixels to lengths of a tile's side");
    shading_ornament_strap strap;
    float kinds PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the other color every second kind of piece takes, as in a checker") SUBJECT(color);
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Most of it a piece takes by a draw of its own") SUBJECT(variation);
    float edge PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Least width of an edge, in lengths of a tile's side, 0 for that of a pixel") USUAL(0.0F, 0.1F) SUBJECT(form);
} imaging_ornament_picture;

typedef enum __attribute__((enum_extensibility(closed))) imaging_courses_cell : uint32_t {
    imaging_courses_cell_rectangle MEANING("Pieces laid in rows, as the numbers below say"),
    imaging_courses_cell_hexagon MEANING("Even cells with a corner to either side, each side as long as a row is high. No number below bears on them"),
    imaging_courses_cell_triangle MEANING("Even triangles of the same side, those with a point down of the second kind. No number below bears on them")
} imaging_courses_cell;

typedef struct imaging_courses {
    imaging_courses_cell cell SUBJECT(pattern);
    float width PARAMETER(parameter_unit_one, 0.001F, 1000.0F, "Length of a piece over the height of its row") USUAL(1.0F, 4.0F) SUBJECT(pattern);
    float offset PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Share of its length a shifted row starts earlier by") SUBJECT(pattern);
    uint32_t offset_every PARAMETER(parameter_unit_one, 0, 16, "Rows from one shifted row to the next, 0 for none") SUBJECT(pattern);
    float squash PARAMETER(parameter_unit_one, 0.05F, 20.0F, "Length of a piece in a squashed row over that in the others, met within a half percent") USUAL(0.5F, 2.0F) SUBJECT(pattern);
    uint32_t squash_every PARAMETER(parameter_unit_one, 0, 16, "Rows from one squashed row to the next, 0 for none") SUBJECT(pattern);
    uint32_t alternating PARAMETER(parameter_unit_one, 0, 1, "1 to give neighbors two kinds, as in a checker") SUBJECT(color);
    uint32_t dotted PARAMETER(parameter_unit_one, 0, 1, "1 for a dot in the middle of each piece, as wide as the strap, in place of lines around it") SUBJECT(form);
} imaging_courses;

static_assert(sizeof(imaging_ornament_picture) == 116U && alignof(imaging_ornament_picture) == 4U && __builtin_offsetof(imaging_ornament_picture, kinds) == 104U);
static_assert(sizeof(imaging_courses) == 32U && alignof(imaging_courses) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
#pragma clang assume_nonnull begin

#ifdef __cplusplus
extern "C" {
#endif

typedef enum __attribute__((enum_extensibility(open))) imaging_ornament_role : uint32_t {
    imaging_ornament_role_colors MEANING("A texel for each imaging_ornament_color, straight, in the encoding of the picture"),
    imaging_ornament_role_shown MEANING("The finished picture, premultiplied"),
    imaging_ornament_role_followed MEANING("First picture its fields read. The others take the roles after it, by their number in the chain")
} imaging_ornament_role;

typedef struct imaging_ornament {
    imaging_ornament_picture picture;
    imaging_canvas canvas MEANING("Lengths and time the fields are read in");
    const shading_ornament_design* _Nullable design MEANING("What is drawn, null for the courses");
    const imaging_courses* _Nullable courses;
    const void* _Nullable fields MEANING("Chain field_graph_lower wrote for controls of the picture, null where nothing follows. The stated width of a strap is the most a field may give");
} imaging_ornament;

[[gnu::nothrow]] MEANING("Rows of an ornament for cells or dots laid in courses, in heights of a row. A block of null asks for the length alone") field_made imaging_courses_build(
    const imaging_courses* courses, const shading_ornament_strap* strap, void* _Nullable block);

[[gnu::nothrow]] MEANING("Pass that paints an ornament in three colors") size_t imaging_ornament_plan(
    const imaging_ornament* ornament, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif

#pragma clang assume_nonnull end
#else

template <typename Color>
[[gnu::always_inline]] static inline auto ornament_painted(const imaging_ornament_picture picture, const Ornament ornament, const float2 pixel, const Color color) -> float4 {
    const metal::float3x2 frame = transform(picture.frame);
    const float2 at = frame * float3(pixel, 1.0F);
    const auto widened = [&](const float2 step) { return step * metal::max(1.0F, picture.edge / metal::max(metal::length(step), FLT_MIN)); };
    const metal::float2x2 seen = metal::transpose(metal::float2x2(widened(frame[0]), widened(frame[1])));
    const Dual_vector<2, 2> place{{{Dual<2>(at.x, seen[0]), Dual<2>(at.y, seen[1])}}};
    const Ornament_sample laid = ornament(picture.strap, place);
    const float turned = picture.kinds * float(laid.kind & 1U) + picture.spread * laid.draws(picture.strap.seed).x;
    const float mean = 0.5F * (picture.kinds + picture.spread);
    const auto ink = [&](const imaging_ornament_color entry) { return premultiply(color(uint(entry))); };
    const float4 ground = metal::mix(ink(imaging_ornament_color_ground), ink(imaging_ornament_color_other_ground), metal::saturate(metal::mix(mean, turned, laid.seen)));
    return metal::mix(ground, ink(imaging_ornament_color_strap), metal::saturate(laid.band.value));
}

#endif
