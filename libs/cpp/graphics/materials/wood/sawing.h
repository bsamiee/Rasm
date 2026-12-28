#pragma once

#include "graphics/materials/layouts/matching.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/random/hash.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.3F) material_sawing {
    simd_float2 leaf PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length and width of a leaf of veneer, 0 for a face in one piece") USUAL(0.0F, 3.0F);
    float distance PARAMETER(parameter_unit_meter, 0.0F, 2.0F, "Distance from the pith to the middle of the face, the first of a matched row") USUAL(0.02F, 0.3F);
    float angle PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Turn of the face away from the rings, 0 flat, 0.79 rift, 1.57 quarter");
    float angle_scatter PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Range of that turn between logs, as a sawyer keeps boards near the quarter") USUAL(0.0F, 0.5F);
    float heading PARAMETER(parameter_unit_radian, -1.5708F, 1.5708F, "Turn of the grain from the length of the board");
    float pitch PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Angle between the face and the stem, 0 along it and 1.57 for end grain");
    float crossing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the boards turned across the others, which shows their ends in the edge of a crossed stack");
    float flipped PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the boards laid with the pith side up, which cup the other way");
    float arc PARAMETER(parameter_unit_per_meter, 0.0F, 100.0F, "Curvature of the path the knife takes, 0 slicing flat and 1 over the distance peeling the log");
    float feed PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth from one matched board or leaf to the next, the saw's kerf included, or that a peel sinks in one turn") USUAL(0.0003F, 0.05F);
    uint32_t flitch PARAMETER(parameter_unit_one, 0U, 1000000U, "Rows of matched boards or leaves from one log before the next log, 0 for all of them");
    float stem_scatter PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Height of the stem boards are cut from") USUAL(0.0F, 6.0F);
    float face_scatter PARAMETER(parameter_unit_meter, 0.0F, 2.0F, "Range of their places across the face") USUAL(0.0F, 0.3F);
    float pith_scatter PARAMETER(parameter_unit_meter, 0.0F, 2.0F, "Range of their distances from the pith") USUAL(0.0F, 0.3F);
    float turn_scatter PARAMETER(parameter_unit_radian, 0.0F, 6.2832F, "Range of their directions about the pith");
    material_match match;
    uint32_t seed MEANING("Draw of the boards");
#ifdef __METAL_VERSION__
    auto cut(const Surface_state held, const Dual<2> level = {}, const Dual_vector<3, 2> motion = {}, const int2 number = int2(0)) const -> struct Wood_cut;
#endif
    STAGE
} material_sawing;

#ifdef __METAL_VERSION__

struct Wood_cut {
    Dual_vector<3, 2> point;
    uint log;
    float pith = 0.0F;
    float2 middle = 0.0F;
    float2 facing = 0.0F;

    static auto coordinates(const Surface_location at, const metal::float3x3 bend = metal::float3x3(0.0F)) -> Dual_vector<3, 2> {
        return Dual_vector<3, 2>::made([&](const int axis) {
            const metal::float2x2 curvature(bend[0][axis], bend[1][axis], bend[1][axis], bend[2][axis]);
            return Dual<2>(at.point[axis], float2(at.dx[axis], at.dy[axis]), curvature);
        });
    }

    auto location() const -> Surface_location {
        const auto steps = metal::transpose(metal::float3x2(point[0].slope, point[1].slope, point[2].slope));
        return {point.value() + float3(0.0F, 0.0F, pith), steps[0], steps[1]};
    }

    auto normal() const -> Dual_vector<3, 2> {
        const auto tangent = [&](const int axis) { return Dual_vector<3, 2>::made([&](const int lane) { return Dual<2>(point[lane].slope[axis], point[lane].curvature[axis]); }); };
        const auto x = tangent(0);
        const auto y = tangent(1);
        const auto face = Dual_vector<3, 2>::made([&](const int axis) {
            const int a = (axis + 1) % 3;
            const int b = (axis + 2) % 3;
            return x[a] * y[b] - x[b] * y[a];
        });
        const Dual<2> extent = length(face);
        return extent.value > 0.0F ? face * (1.0F / extent) : Dual_vector<3, 2>{};
    }

    auto direction(const Dual<3> axis) const -> Dual_vector<3, 2> {
        const auto heading = gradient(axis.without_unresolved_variance());
        const Dual<3> extent = length(heading);
        return Dual_vector<3, 2>::made([&](const int lane) { return extent.value > 0.0F ? composed<3>(heading[lane] / extent, point) : Dual<2>(); });
    }

    auto dried(const Dual<2> along, const float breadth, const float2 lost, const float spiral) const -> Dual<2> {
        const Dual<2> y = point[1].without_unresolved_variance();
        const Dual<2> z = point[2].without_unresolved_variance();
        const float2 across(-facing.y, facing.x);
        const float distance = metal::length(middle);
        const float nearness = safe_div(1.0F, distance);
        const Dual<2> beside = (y - middle.x) * across.x + (z - middle.y) * across.y;
        const Dual<2> swing = safe_div(z * middle.x - y * middle.y, length(y, z)) * nearness;
        const Dual<2> lever = z * facing.x - y * facing.y;
        const float leaning = wedge(middle, across) * nearness * (middle.y * facing.x - middle.x * facing.y) * nearness;
        const float winding = 2.0F * spiral * lost.y / ((1.0F + lost.y) * metal::length(float2(distance, breadth)));
        return (swing * lever - beside * leaning) * (lost.y - lost.x) + along * beside * winding;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_sawing::cut(const Surface_state held, const Dual<2> level, const Dual_vector<3, 2> motion, const int2 number) const -> Wood_cut {
    const auto point = Wood_cut::coordinates(held.stock) + motion;
    const bool drawn = match == material_match_random;
    const bool whole = match == material_match_continuous;
    const bool leafed = !whole && metal::any(leaf > 0.0F);
    const float2 cell = leafed ? metal::floor(safe_div(point.value().xy, float2(leaf))) : whole ? float2(0.0F) : float2(number);
    const Matched_piece piece = Matched_piece::of(match, cell, flitch);

    const int panel = as_type<int>(held.element);
    const uint log = drawn && !leafed ? held.element : hashed(int4(int2(piece.block), leafed ? panel : 0, int(!drawn)), seed).x;
    const float4 place = float4(stem_scatter, face_scatter, pith_scatter, turn_scatter) * (unit_draws(int4(as_type<int>(log), 0, 0, 0), seed) - float4(0.0F, 0.5F, 0.5F, 0.5F));
    const float2 laid = unit_draws(int4(int2(cell), panel, 2), seed).xy;
    const float side = laid.y < flipped ? -1.0F : 1.0F;
    const Dual_vector<2, 2> planar{{{point[0], point[1]}}};
    const auto local = rotation(-heading) * ((planar - (piece.seat + 0.5F) * float2(leaf)) * (piece.facing * float2(1.0F, side)));

    const float below = feed * piece.order;
    const Dual<2> run = local[1] + place.y;
    const float turned = run.value * arc;
    const float2 onward = bearing(-turned);
    const float2 outward(-onward.y, onward.x);
    const Dual<2> height = (point[2] + level.without_unresolved_variance()) * side - below - run * (feed * arc / math_tau);
    const float2 track = run.value * safe_div(metal::sin(0.5F * turned), 0.5F * turned, 1.0F) * bearing(-0.5F * turned);
    const auto path = Dual_vector<2, 2>::made([&](const int axis) {
        const Dual<2> travel = run.mapped(track[axis], onward[axis], -arc * outward[axis]);
        return travel + height * run.mapped(outward[axis], arc * onward[axis], -arc * arc * outward[axis]);
    });

    const float2 lean = bearing(pitch + M_PI_2_F * float(laid.x < crossing));
    const auto skew = rotation(angle + angle_scatter * (unit_draws(int4(as_type<int>(log), 1, 0, 0), seed).x - 0.5F));
    const auto azimuth = rotation(place.w);
    const float2 center(0.0F, distance + place.z);
    const Dual_vector<2, 2> section{{{path[0], local[0] * lean.y + path[1] * lean.x}}};
    const auto seated = azimuth * (skew * section + center);
    return {
        {{{local[0] * lean.x - path[1] * lean.y + place.x, seated[0], seated[1]}}},
        log,
        0.0F,
        azimuth * (skew * float2(place.y, -below * lean.x) + center),
        azimuth * (skew * float2(0.0F, side * lean.x))
    };
}

inline auto material_sawing::operator()(const Surface_state held) const -> Surface_state {
    const Wood_cut sawn = cut(held);
    return held.with<&Surface_state::stock, &Surface_state::element>(sawn.location(), sawn.log);
}

#endif
