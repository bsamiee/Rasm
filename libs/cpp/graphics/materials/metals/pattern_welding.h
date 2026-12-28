#pragma once

#include "data/parameters/vectors.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/layering.h"
#include "graphics/materials/tooling/tool_marks.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) material_forging {
    packed_float2 pieces PARAMETER(parameter_unit_meter,
        0.0F,
        1.0F,
        "Length and width of a piece welded beside the next. Bars seen along their length have no length here, tiles cut from the end of a bar have both, a billet in one piece neither")
        USUAL(0.0F, 0.04F);
    float slice PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length of bar from one piece to the next cut from it, 0 where all show the same place") USUAL(0.001F, 0.04F);
    uint32_t turns PARAMETER(parameter_unit_one, 0, 3, "Quarter turns about its bar from one piece to the next, tiles counting around the corner four of them share");
    uint32_t mirrored PARAMETER(parameter_unit_one, 0, 1, "1 where every other piece is turned over, its layers meeting those beside it and its twist running the other way");
    float twist PARAMETER(parameter_unit_per_meter, 0.0F, 1000.0F, "Turns a bar takes over a meter") USUAL(10.0F, 100.0F);
    float ground PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the half thickness of a bar ground off, straight lines near its skin at 0 and curls through its axis at 1");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction bars and rows of tiles run in");
    uint32_t seed SEED("Draw of the places pieces were cut from");
#ifdef __METAL_VERSION__
    auto steps() const -> shading_pattern_steps { return grid_steps(2.0F * float2(pieces), direction); }

    auto undone(const struct Surface_location at, const Pattern_period period, const bool beyond) const -> struct Billet_place;
#endif
} material_forging;

typedef struct ROLE(finish, 0.08F) SUBJECT(pattern) material_pattern_weld {
    material_layering billet MEANING("Two steels forged in alternating beds, folded and ground across. Laminae thinner than a bed alternate again inside it, reversing order between beds");
    material_forging forging MEANING("Bars and tiles the billet was cut into and welded from. Marks pressed or cut into its face and ground flat in earlier passes bend the layers as well");
    packed_float3 darkened COLOR("Share of the clean metal's light the steel an acid darkens keeps, however often it is etched, linear Rec.709");
    float etch PARAMETER(parameter_unit_meter, 0.0F, 0.0005F, "Depth the acid takes from that steel") USUAL(0.000002F, 0.00005F);
    float undercut PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Width over which the step between the steels rounds off") USUAL(0.000005F, 0.0001F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness the acid leaves") USUAL(0.25F, 0.6F);
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<shading_pattern_steps, 1> { return {{forging.steps()}}; }
#endif
    STAGE
} material_pattern_weld;

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

struct Billet_place {
    Surface_location at;
    Dual<2> weld MEANING("Meters to the weld with the next piece") = FLT_MAX;
};

struct Etched_steel {
    Dual<2> share;
    uint key;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_forging::undone(const Surface_location at, const Pattern_period period, const bool beyond) const -> Billet_place {
    return by_reference([&]() __attribute__((always_inline)) -> Billet_place {
        constexpr float slices = 64.0F;
        const float2 pitch(pieces);
        const auto worked = [&]() __attribute__((always_inline)) -> Billet_place {
            const Repeating_lattice lattice = repeating(steps(), period.on(at));
            const auto face = lattice.stated * in_plane(at);
            const Dual<2> depth = at.along(float3(0.0F, 0.0F, 1.0F));
            const float2 nearest = metal::rint(safe_div(face.value(), pitch));
            const auto margin = [&](const int axis)
                                    __attribute__((always_inline)) { return pitch[axis] > 0.0F ? 0.5F * pitch[axis] - abs(face[axis] - nearest[axis] * pitch[axis]) : Dual<2>(FLT_MAX); };
            const int side = int(margin(1).value < margin(0).value);
            const float2 across = metal::copysign(float2(float(side == 0), float(side == 1)), face.value() - nearest * pitch);
            const float2 cell = beyond ? nearest + across : nearest;
            const auto own = face - cell * pitch;

            const bool tiled = pitch.x > 0.0F;
            const int2 odd = int2(cell) & 1;
            const int2 pair = (int2(cell) - odd) / 2;
            const int2 home = 2 * (tiled ? lattice.wrapped(pair) : lattice.wrapped(pair.yx).yx) + odd;
            const float2 facing = mirrored != 0U ? 1.0F - 2.0F * float2(odd) : float2(1.0F);
            const Dual<2> bar = (tiled ? depth : face[0]) + slice * metal::floor(slices * unit_draws(home, seed).x);
            const Dual<2> beside = tiled ? own[0] * facing.x : own[1] * facing.y;
            const Dual<2> above = tiled ? own[1] * facing.y : depth + 0.5F * pitch.y * (1.0F - ground);
            const int corner = odd.y != 0 ? 3 - odd.x : odd.x;
            const auto turn = bearing(bar * (math_tau * twist) + M_PI_2_F * float((uint(corner) * turns) & 3U));
            return {Surface_location::of(Dual_vector<3, 2>{{{bar, turn[0] * beside + turn[1] * above, turn[0] * above - turn[1] * beside}}}), margin(side)};
        };
        return metal::max3(pitch.x, pitch.y, twist) > 0.0F ? worked() : Billet_place{at};
    });
}

[[gnu::always_inline]] inline auto material_pattern_weld::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location face = held.stock.moved(held.stock.normal(), -held.taken.field());
    const bool laminated = billet.laminae.thickness > 0.0F && billet.laminae.thickness < billet.beds.thickness;
    const auto etched = [&](const Surface_location cut) -> Etched_steel {
        const Strata_point at = billet.restored(cut);
        const Layer bed = billet.bed(at, Layer_grading{});
        const Layer lamina = laminated ? billet.laminated(at, bed, Layer_grading{}).lamina : bed;
        const auto order = [&](const Layer& band, const material_rhythm rhythm) {
            const float width = rhythm.gradation * rhythm.thickness / (1.0F + metal::abs(rhythm.fading));
            const float shift = width * rhythm.fading * (band.nearest == band.index ? 1.0F : -1.0F);
            const Dual<2> across = shape_coverage(along(band.contact, cut) - shift, metal::length(float2(undercut, 2.0F * width)));
            return (1.0F - 2.0F * across) * along((band.index & 1) != 0 ? -band.resolved : band.resolved, cut);
        };
        const Dual<2> beds = order(bed, billet.beds);
        return {0.5F * (1.0F - (laminated ? beds * order(lamina, billet.laminae) : beds)), laminated ? branch(bed.key, lamina.key) : bed.key};
    };
    const Billet_place own = forging.undone(face, held.period, false);
    const Etched_steel seen = fold(Steps<2U>(own.weld.value < face.footprint() ? 2U : 1U), Etched_steel{}, [&](const uint index, const Etched_steel here) -> Etched_steel {
        const Etched_steel next = etched(index == 0U ? own.at : forging.undone(face, held.period, true).at);
        return index == 0U ? next : Etched_steel{mix(next.share, here.share, shape_coverage(-own.weld)), here.key};
    });
    const auto dark = with<&shading_surface_properties::conductor, &shading_surface_properties::roughness>(
        held.surface, float4(held.metal_bands().color() * float3(darkened), held.surface.conductor.a), metal::max(roughness, held.surface.roughness));
    const Dual<2> sunk = seen.share * -etch;
    return Worked_relief::sunk(held, sunk, etch, laminated ? billet.laminae.thickness : billet.beds.thickness)
        .replaced(dark, seen.share, held.constituent + 1U)
        .with<&Surface_state::element, &Surface_state::taken>(seen.key, held.taken.field() - sunk);
}

#endif
