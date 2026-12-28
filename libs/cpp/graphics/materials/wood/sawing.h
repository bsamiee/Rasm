#pragma once

#include "graphics/materials/layouts/matching.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.3F) material_sawing {
    simd_float2 leaf PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length and width of a leaf of veneer, 0 for a face in one piece") USUAL(0.0F, 3.0F);
    float distance PARAMETER(parameter_unit_meter, 0.0F, 2.0F, "Distance from the pith to the middle of the face, the first of a matched row") USUAL(0.02F, 0.3F);
    float angle PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Turn of the face away from the rings, 0 flat, 0.79 rift, 1.57 quarter");
    float angle_scatter PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Range of that turn between logs, as a sawyer keeps boards near the quarter") USUAL(0.0F, 0.5F);
    float direction PARAMETER(parameter_unit_radian, -1.5708F, 1.5708F, "Direction the grain runs in from the length of the board");
    float dip PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Angle between the face and the stem, 0 along it and 1.57 for end grain");
    float crossing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the boards turned across the others, which shows their ends in the edge of a crossed stack");
    float flipped PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the boards laid with the pith side up, which cup the other way");
    float arc PARAMETER(parameter_unit_per_meter, 0.0F, 100.0F, "Curvature of the path the knife takes, 0 slicing flat and 1 over the distance peeling the log");
    float feed PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth from one matched board or leaf to the next, the saw's kerf included, or that a peel sinks in one turn") USUAL(0.0003F, 0.05F);
    float kerf PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Share of that depth the saw turned to dust, 0 for a knife. The two faces of one cut lie this far apart") USUAL(0.0F, 0.005F);
    uint32_t flitch PARAMETER(parameter_unit_one, 0U, 1000000U, "Rows of matched boards or leaves from one log before the next log, 0 for all of them");
    float stem_scatter PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Height of the stem boards are cut from") USUAL(0.0F, 6.0F);
    float face_scatter PARAMETER(parameter_unit_meter, 0.0F, 2.0F, "Range of their places across the face") USUAL(0.0F, 0.3F);
    float pith_scatter PARAMETER(parameter_unit_meter, 0.0F, 2.0F, "Range of their distances from the pith") USUAL(0.0F, 0.3F);
    float turn_scatter PARAMETER(parameter_unit_radian, 0.0F, 6.2832F, "Range of their directions about the pith");
    material_match match;
    uint32_t seed SEED("Draw of the boards");
#ifdef __METAL_VERSION__
    auto row() const -> float2 { return float2(match == material_match_box ? 2.0F : 1.0F, match == material_match_box || match == material_match_book ? 2.0F : 1.0F); }

    auto spacings() const -> metal::array<Pattern_steps, 1> { return {{grid_steps(match == material_match_continuous ? float2(0.0F) : row() * leaf)}}; }

    auto cut(const Surface_state held, const Dual<2> level = {}, const Dual_vector<3, 2> motion = {}) const -> struct Wood_cut;
#endif
    STAGE
} material_sawing;

#ifdef __METAL_VERSION__

struct Wood_cut {
    Dual_vector<3, 2> point MEANING("Place in the log: along the stem, then two axes across it");
    uint log MEANING("Which log, the same for every board of one flitch");
    float pith = 0.0F;

    auto location() const -> Surface_location { return Surface_location::of({{{point[0], point[1], point[2] + pith}}}); }

    auto outward() const -> Dual_vector<3, 2> {
        const auto step = [&](const int side) { return Dual_vector<3, 2>::made([&](const int axis) { return Dual<2>(point[axis].slope[side], point[axis].curvature[side]); }); };
        const auto right = step(0);
        const auto down = step(1);
        const auto face = Dual_vector<3, 2>::made([&](const int axis) {
            const int a = (axis + 1) % 3;
            const int b = (axis + 2) % 3;
            return right[b] * down[a] - right[a] * down[b];
        });
        const Dual<2> extent = length(face);
        return extent.value > 0.0F ? face * (1.0F / extent) : Dual_vector<3, 2>{};
    }

    auto direction(const Dual<3> axis) const -> Dual_vector<3, 2> {
        const auto heading = gradient(axis.without_unresolved_variance());
        const Dual<3> extent = length(heading);
        return Dual_vector<3, 2>::made([&](const int lane) { return extent.value > 0.0F ? composed<3>(heading[lane] / extent, point) : Dual<2>(); });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_sawing::cut(const Surface_state held, const Dual<2> level, const Dual_vector<3, 2> motion) const -> Wood_cut {
    const bool drawn = match == material_match_random;
    const bool boxed = match == material_match_box;
    const bool whole = match == material_match_continuous;
    const bool leafed = !whole && metal::any(leaf > 0.0F);

    // --- [PLACE_IN_THE_ROW]

    const float2 run = float3(held.unit.along).xy;
    const float2 middle = float3(held.unit.center).xy;
    const auto own = held.unit.within.coordinates() + motion;
    const Dual_vector<2, 2> face{{{own[0], own[1]}}};
    const auto laid = whole ? rotation(run) * face + middle : face + float2(drawn || boxed ? 0.0F : metal::dot(middle, run), 0.0F);
    const Lattice_repeat leaves = Lattice_repeat::fitted(held.period, float2(leaf), row());
    const float2 index = leafed ? metal::floor(safe_div(laid.value(), leaves.pitch)) : whole ? float2(0.0F) : float2(int3(held.unit.address).xy);
    const float2 cell = leafed ? leaves.wrapped(index) : index;
    const Matched_piece piece = Matched_piece::of(match, cell, flitch);
    const float2 seat = leafed ? (index - cell + piece.seat + 0.5F) * leaves.pitch : float2(0.0F);

    // --- [PLACE_IN_THE_LOG]

    const int panel = as_type<int>(held.element);
    const uint yard = branch(seed, held.object.object ^ mixed_word(held.object.instance));
    const uint log = drawn && !leafed ? held.element : hashed(int4(int2(piece.block), leafed ? panel : 0, int(!drawn)), yard).x;
    const float4 place = float4(stem_scatter, face_scatter, pith_scatter, turn_scatter) * (unit_draws(int4(as_type<int>(log), 0, 0, 0), seed) - float4(0.0F, 0.5F, 0.5F, 0.5F));
    const float2 draw = unit_draws(int4(int2(cell), panel, 2), seed).xy;
    const float lying = draw.y < flipped ? -1.0F : 1.0F;
    const float side = lying * piece.turned();
    const auto local = rotation(-direction) * ((laid - seat) * (piece.facing * float2(1.0F, lying)));

    const Dual<2> along = local[1] + place.y;
    const Dual<2> height = (own[2] + level.without_unresolved_variance()) * side - piece.depth(feed, kerf, side) - along * (feed * arc / math_tau);
    const float turned = along.value * arc;
    const float2 onward = bearing(-turned);
    const float2 outward(-onward.y, onward.x);
    const float2 track = along.value * safe_div(metal::sin(0.5F * turned), 0.5F * turned, 1.0F) * bearing(-0.5F * turned);
    const auto path = Dual_vector<2, 2>::made([&](const int axis) {
        const Dual<2> travel = along.mapped(track[axis], onward[axis], -arc * outward[axis]);
        return travel + height * along.mapped(outward[axis], arc * onward[axis], -arc * arc * outward[axis]);
    });

    const float2 lean = bearing(dip + M_PI_2_F * float(draw.x < crossing));
    const float opened = angle + angle_scatter * (unit_draws(int4(as_type<int>(log), 1, 0, 0), seed).x - 0.5F);
    const Dual_vector<2, 2> section{{{path[0], local[0] * lean.y + path[1] * lean.x}}};
    const auto seated = rotation(place.w) * (rotation(opened) * section + float2(0.0F, distance + place.z));
    return {{{{local[0] * lean.x - path[1] * lean.y + place.x, seated[0], seated[1]}}}, log};
}

inline auto material_sawing::operator()(const Surface_state held) const -> Surface_state {
    const Wood_cut sawn = cut(held);
    return held.with<&Surface_state::stock, &Surface_state::element>(sawn.location(), sawn.log);
}

#endif
