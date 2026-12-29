#pragma once

#include "data/parameters/vectors.h"
#include "graphics/materials/layouts/matching.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.3F) SUBJECT(relief) material_sawing {
    simd_float2 leaf PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length and width of a leaf of veneer, 0 along a side it runs on without a joint, as a sheet peeled round the log does")
        USUAL(0.0F, 3.0F);
    float distance PARAMETER(parameter_unit_meter, 0.0F, 2.0F, "Distance from the pith to the middle of the face, the first of a matched row") USUAL(0.02F, 0.3F);
    float height PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Place up the stem of the middle of the piece, before its scatter") USUAL(0.0F, 6.0F);
    float across PARAMETER(parameter_unit_meter, -2.0F, 2.0F, "Place of the middle of the piece across that face, before its scatter") USUAL(-0.3F, 0.3F);
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Side of the pith the piece comes from, before its scatter, counted as the sides limbs leave on");
    float angle PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Turn of the face away from the rings, 0 flat, 0.79 rift, 1.57 quarter");
    float angle_scatter PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Range of that turn between logs, as a sawyer keeps boards near the quarter") USUAL(0.0F, 0.5F);
    float rift_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of flitches sawn across the rings at 45 to 90 degrees, the rest at the stated face angle");
    float direction PARAMETER(parameter_unit_radian, -1.5708F, 1.5708F, "Direction the grain runs in from the length of the board");
    float dip PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Angle between the face and the stem, 0 along it and 1.57 for end grain");
    float dip_scatter PARAMETER(
        parameter_unit_radian, 0.0F, 1.5708F, "Range of that angle between logs, as few lie dead straight on the saw. It arches the years on a flat face and runs its pores out") USUAL(0.0F, 0.12F);
    float crossing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the boards turned across the others, which shows their ends in the edge of a crossed stack");
    float flipped PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the boards laid with the pith side up, which cup the other way and show the hollow of a split culm");
    float reversed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the boards laid with their tips the other way");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 5.0F, "Outer radius of the stem fitted to each unit. Zero gives a flat face") USUAL(0.005F, 0.3F);
    float wall PARAMETER(parameter_unit_meter, 0.0F, 5.0F, "Culm wall thickness. A full radius gives a solid stem") USUAL(0.003F, 0.02F);
    float bevel PARAMETER(parameter_unit_radian, -1.56F, 1.56F, "Cut angle from square. Positive at the foot, negative at the head, zero hides both ends");
    float bow PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Farthest it strays sideways, over its radius") USUAL(0.0F, 0.2F);
    float bow_length PARAMETER(parameter_unit_meter, 0.01F, 100.0F, "Length over which it strays") USUAL(0.3F, 3.0F);
    float arc PARAMETER(parameter_unit_per_meter, 0.0F, 100.0F, "Curvature of the path the knife takes, 0 slicing flat and 1 over the distance peeling the log");
    float feed PARAMETER(
        parameter_unit_meter, 0.0F, 0.1F, "Depth from one matched board or leaf to the next, the saw's kerf included, or that a peel sinks in one turn, none on a tile that closes round the log")
        USUAL(0.0003F, 0.05F);
    float kerf PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Share of that depth the saw turned to dust, 0 for a knife. The two faces of one cut lie this far apart") USUAL(0.0F, 0.005F);
    uint32_t flitch PARAMETER(parameter_unit_one, 0U, 1000000U, "Rows of matched boards or leaves from one log before the next log, 0 for all of them");
    float stem_scatter PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Height of the stem boards are cut from") USUAL(0.0F, 6.0F);
    float face_scatter PARAMETER(parameter_unit_meter, 0.0F, 2.0F, "Range of their places across the face") USUAL(0.0F, 0.3F);
    float pith_scatter PARAMETER(parameter_unit_meter, 0.0F, 2.0F, "Range of their distances from the pith") USUAL(0.0F, 0.3F);
    float turn_scatter PARAMETER(parameter_unit_radian, 0.0F, 6.2832F, "Range of their directions about the pith");
    material_match match;
    uint32_t shared PARAMETER(parameter_unit_one, 0U, 1U, "1 where every piece of every object comes from one log, as the parts of a chair do, 0 where each object has logs of its own");
    uint32_t seed SEED("Draw of the boards");
#ifdef __METAL_VERSION__
    auto joints() const -> bool2 { return match != material_match_continuous && leaf > 0.0F; }

    MEANING("Girth of the log along the side of a tile a peel runs round it, 0 for a flat cut, along a side that ends at joints, and at a slant, which no tile closes") auto girth() const -> float2 {
        const bool2 onward = metal::abs(bearing(direction)).yx > 1.0F - 0x1p-20F;
        return metal::select(float2(0.0F), float2(safe_div(math_tau, arc)), onward && !joints());
    }

    auto spacings() const -> metal::array<shading_pattern_steps, 1> { return {{grid_steps(metal::select(girth(), Matched_piece::period(match) * leaf, joints()))}}; }

    auto cut(const Surface_state& held, const Dual<2> level = {}, const Dual_vector<3, 2>& motion = {}) const -> struct Wood_cut;
#endif
    STAGE
} material_sawing;

#ifdef __METAL_VERSION__

struct Wood_cut {
    Dual_vector<3, 2> point MEANING("Place in the log: along the stem, then two axes across it");
    uint log MEANING("Which log, the same for every board of one flitch");
    float outward MEANING("1 where right crossed with down points out of the board there, -1 where it points in");
    float pith = 0.0F;
    float visibility = 1.0F;
    Dual<2> rise MEANING("Meters a stem left round stands over a flat face here") = 0.0F;
    Dual<2> beyond MEANING("Meters past the side of such a stem") = -INFINITY;

    auto location() const -> Surface_location { return Surface_location::of({{{point[0], point[1], point[2] + pith}}}, outward); }

    [[gnu::always_inline]] auto raised(const Dual<2> height) const -> Wood_cut {
        const float3 out = location().normal();
        return with<&Wood_cut::point>(*this, Dual_vector<3, 2>::made([&](const int axis) { return point[axis] + height * out[axis]; }));
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_sawing::cut(const Surface_state& held, const Dual<2> level, const Dual_vector<3, 2>& motion) const -> Wood_cut {
    return by_reference([&]() __attribute__((always_inline)) -> Wood_cut {
        const bool scattered = match == material_match_random;
        const bool boxed = match == material_match_box;
        const bool whole = match == material_match_continuous;
        const bool round = radius > 0.0F;

        // --- [ROUND_PIECES]

        const Surface_location within = held.unit.within;
        const float2 half_extent = float3(held.unit.half_extent).xy;
        const bool pieced = present(half_extent) && metal::all(half_extent > 0.0F);
        const float growth = round && pieced ? radius / half_extent.y : 1.0F;
        const float drawn = round ? safe_div(growth, metal::length(metric_relief(held.site, plane_axis(within, float2(1.0F, 0.0F))).slope), growth) : 1.0F;
        const auto own = (within * float3(drawn, growth, growth)).coordinates() + motion;
        const auto bowed = [&]() __attribute__((always_inline)) {
            const float span = 2.0F * half_extent.x * drawn;
            const float waves = pieced ? metal::max(metal::rint(span / bow_length), 1.0F) / span : 1.0F / bow_length;
            return own[1] - (0.5F * bow * radius) * bearing_pi(2.0F * (own[0] * waves + unit_draws(held.element, seed).x))[1];
        };

        // --- [PLACE_IN_THE_ROW]

        const float2 run = float3(held.unit.along).xy;
        const float2 middle = float3(held.unit.center).xy;
        const Dual_vector<2, 2> face{{{own[0], round && bow != 0.0F ? bowed() : own[1]}}};
        const auto laid = whole ? rotation(run) * face + middle : face + float2(scattered || boxed ? 0.0F : metal::dot(middle, run), 0.0F);
        const Pattern_period tile = held.period.on(whole ? held.site : within);
        const bool leafed = metal::any(joints());
        const Lattice_repeat leaves = leafed ? Lattice_repeat::fitted(tile, float2(leaf), Matched_piece::period(match)) : Lattice_repeat{};
        const float2 index = leafed ? metal::floor(safe_div(laid.value(), leaves.pitch)) : whole ? float2(0.0F) : float2(int3(held.unit.address).xy);
        const float2 cell = leaves.wrapped(index);
        const Matched_piece piece = Matched_piece::of(match, cell, flitch);
        const float2 seat = (index - cell + piece.seat + 0.5F) * leaves.pitch;

        // --- [PLACE_IN_THE_LOG]

        const int panel = as_type<int>(held.element);
        const uint yard = branch(seed, held.object.object ^ shading_mixed_word(held.object.instance));
        const uint lot = scattered && !leafed ? held.element : hashed(int4(int2(piece.block), leafed ? panel : 0, int(!scattered)), yard).x;
        const uint log = shared != 0U ? branch(seed, 0U) : lot;
        const float4 place = float4(height, across, distance, turn)
                             + float4(stem_scatter, face_scatter, pith_scatter, turn_scatter) * (unit_draws(int4(as_type<int>(lot), 0, 0, 0), seed) - float4(0.0F, 0.5F, 0.5F, 0.5F));
        const float4 draw = unit_draws(int4(int2(cell), panel, 2), seed);
        const float lying = draw.y < flipped ? -1.0F : 1.0F;
        const float tip = draw.z < reversed ? -1.0F : 1.0F;
        const float side = lying * piece.turned();
        const float2 facing = piece.facing * float2(tip, lying * tip);
        const auto local = rotation(-direction) * ((laid - seat) * facing);
        struct Section {
            Dual<2> surface;
            Dual<2> edge;
            float visibility;
        };
        const auto arched = [&]() __attribute__((always_inline)) -> Section {
            const float bore = metal::max(radius - wall, 0.0F);
            const auto chord = [&](const float reach) { return sqrt(max((reach - face[1]) * (reach + face[1]), 0.0F)); };
            const Dual<2> edge = abs(face[1]) - radius;
            const Dual<2> crown = chord(radius);
            const Dual<2> bottom = -chord(bore);
            const Dual<2> from_end = half_extent.x * drawn + face[0] * (facing.x * metal::copysign(1.0F, bevel));
            const float slant = metal::tan(metal::abs(bevel));
            const auto sheared = [&]() __attribute__((always_inline)) -> Section {
                const Dual<2> plane = from_end / slant - radius;
                const Dual<2> opening = length(face[1], plane);
                const Dual<2> hollow = outline_coverage(opening, 2.0F * bore);
                const float inset = metal::max(plane.value - bottom.value, 0.0F);
                const float lost = hollow.value * safe_div(inset * inset, inset * inset + bore * bore);
                return {mix(min(plane, crown), bottom, hollow), plane.value < 0.0F ? opening - radius : edge, 1.0F - lost};
            };
            return pieced && lying > 0.0F && slant > 0.0F && from_end.value < 2.0F * radius * slant ? sheared() : Section{lying > 0.0F ? crown : bottom, edge, 1.0F};
        };
        const Section extent = round ? arched() : Section{};

        // --- [PATH_OF_THE_KNIFE]

        const Lattice_repeat turns = arc != 0.0F ? Lattice_repeat::fitted(tile, girth()) : Lattice_repeat{};
        const bool closed = metal::any(turns.count > 0.0F);
        const float curve = closed ? math_tau / metal::max(turns.pitch.x, turns.pitch.y) : arc;
        const float wider = safe_div(1.0F, curve) - safe_div(1.0F, arc);
        constexpr float centered = 0x1p-4F;
        const bool rolled = match == material_match_slip && metal::abs(arc * distance - 1.0F) < centered;
        const float clipped = leafed ? leaves.pitch.y : pieced ? 2.0F * half_extent.y : 0.0F;
        const Dual<2> along = local[1] + (place.y + (rolled ? piece.order * clipped : 0.0F));
        const Dual<2> depth =
            (own[2] + extent.surface + level.without_unresolved_variance()) * side - (rolled ? 0.0F : piece.depth(feed, kerf, side)) - along * (closed ? 0.0F : feed * arc / math_tau);
        const auto curved = [&]() __attribute__((always_inline)) {
            const float turned = along.value * curve;
            const float2 onward = bearing(-turned);
            const float2 outward(-onward.y, onward.x);
            const float2 track = along.value * sinc(turned / math_tau) * bearing(-0.5F * turned) + float2(0.0F, wider);
            return Dual_vector<2, 2>::made([&](const int axis) {
                const Dual<2> travel = along.mapped(track[axis], onward[axis], -curve * outward[axis]);
                return travel + depth * along.mapped(outward[axis], curve * onward[axis], -curve * curve * outward[axis]);
            });
        };
        const Dual_vector<2, 2> path = curve != 0.0F ? curved() : Dual_vector<2, 2>{{{along, depth}}};

        const float4 sawing = unit_draws(int4(as_type<int>(lot), 1, 0, 0), seed);
        const float2 stray = sawing.xy - 0.5F;
        const float opened = sawing.z < rift_share ? M_PI_2_F * (0.5F + 0.5F * sawing.w) : angle + angle_scatter * stray.x;
        const float2 lean = bearing(dip + dip_scatter * stray.y + M_PI_2_F * float(draw.x < crossing));
        const Dual_vector<2, 2> section{{{path[0], local[0] * lean.y + path[1] * lean.x}}};
        const auto seated = rotation(place.w) * (rotation(opened) * section + float2(0.0F, place.z));
        const Wood_cut flat{{{{local[0] * lean.x - path[1] * lean.y + place.x, seated[0], seated[1]}}}, log, within.outward};
        const auto rounded = [&]() __attribute__((always_inline)) -> Wood_cut {
            const float seen = frequency_clamp(held.site.footprint() * growth / (2.0F * radius));
            const Dual<2> rise = (extent.surface / growth - radius) * seen + unresolved_slopes(plane_axis(within, float2(0.0F, 1.0F)), 1.0F, seen);
            return with<&Wood_cut::rise, &Wood_cut::beyond, &Wood_cut::visibility>(flat, rise, extent.edge / growth, extent.visibility);
        };
        return round ? rounded() : flat;
    });
}

[[gnu::always_inline]] inline auto material_sawing::operator()(const Surface_state held) const -> Surface_state {
    const Wood_cut sawn = cut(held);
    const Surface_state flat = held.with<&Surface_state::stock, &Surface_state::element>(sawn.location(), sawn.log);
    const auto rounded = [&]() __attribute__((always_inline)) {
        const auto parted = with<&shading_surface_properties::opacity>(held.surface, held.surface.opacity * shape_coverage(sawn.beyond).value);
        return flat
            .with<&Surface_state::surface, &Surface_state::edge, &Surface_state::contact, &Surface_state::local_visibility>(
                parted, max(held.edge, sawn.beyond), metal::max(held.gap.value - sawn.beyond.value, 0.0F), held.local_visibility * sawn.visibility)
            .raised(sawn.rise);
    };
    return radius > 0.0F ? rounded() : flat;
}

#endif
