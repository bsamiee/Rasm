#pragma once

#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.05F) SUBJECT(pattern) material_foaming {
    float size PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance from one cell to the next across the direction the foam rose in, 0 for none") USUAL(0.0003F, 0.02F);
    float sizes PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of the sizes of the cells, 0 for cells alike and 1 for small ones beside large ones");
    float randomness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far cells stray from a grid, 0 for squares and 1 for places at random") USUAL(0.6F, 1.0F);
    float wall PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mean width of a wall over that distance") USUAL(0.02F, 0.3F);
    float wall_spread PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Farthest a wall departs from that width, over it. Past 1 some are missing and their cells run together") USUAL(0.0F, 1.0F);
    float corner PARAMETER(parameter_unit_one, 0.0F, 0.6F, "Radius of the corners of a cell over that distance, which thickens walls where they meet") USUAL(0.1F, 0.5F);
    uint32_t nested PARAMETER(parameter_unit_one, 0, 3, "Further sets of cells, each in the walls of the one before");
    float ratio PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Size of the cells of each such set over the one before") USUAL(0.3F, 0.6F);
    float depth PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Depth of a cell over that distance. Below 0 each stands up as a dome under its film, as a bubble at the top of suds") USUAL(-0.15F, 1.0F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that depth that differs from one cell to the next, as a cut meets them high and low");
    float easing PARAMETER(parameter_unit_one, 0.55F, 4.0F, "Section of a cell: near 0.55 a ball's with an upright rim, 1 a bowl's, 2 a dish that eases into its walls") USUAL(0.6F, 2.0F);
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the foam rose in");
    float stretch PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Length of a cell in that direction over its width, alike every way up to 1") USUAL(1.0F, 2.5F);
    float irregularity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of an outline over half the width of a cell") USUAL(0.0F, 0.3F);
    material_marks_rows openings MEANING("What lies in the hollows, in order: openings into the cells behind, or below a depth of 0 films that close a cell part of the way down");
    float closing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the open area a molded face closes, its walls the wider and its cells the shallower. 1 for a sound skin");
    float skin PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth over which that falls to 0.37 as a blade goes in, 0 where the foam is alike all through") USUAL(0.0F, 0.01F);
    float glow PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Further times light meets the walls of the deepest cells before it leaves") USUAL(0.0F, 2.0F);
    uint32_t seed SEED("Draw of the cells");
    STAGE
} material_foaming;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_foaming::operator()(const Surface_state held) const -> Surface_state {
    const auto opened = [&] {
        constexpr float floors = 0.5F;
        const Dual<2> cut = max(held.surroundings.worn, 0.0F);
        const Surface_location whole = held.stock.moved(held.stock.normal(), cut);
        const Surface_location face = metal::transpose(shading::basis(whole.normal(), float3(1.0F, 0.0F, 0.0F))) * whole;
        const Dual<2> open = 1.0F - (skin > 0.0F ? exp(cut * (-1.0F / skin)) : Dual<2>(1.0F)) * closing;

        const Surface_location risen = lay_axes(turn, stretch) * face;
        const Place<2, 2, true> flat{in_plane(risen), metal::float2x2(1.0F), int2(0), branch(seed, 0U), 0U};
        const auto even = flat.repeating(risen.tile(), float2(size));
        const auto bent = irregularity > 0.0F ? even.moved(even.at + gradient_noise(branch(seed, 1U)).vector(0.5F * irregularity)(even)) : even;
        const Cell_walls stated{wall, wall_spread, corner};
        const Cell_walls walls = open.value < 1.0F ? stated.covering(1.0F - open.value * (1.0F - stated.share(sizes)), sizes) : stated;
        const auto cell = walled(Cells<Euclidean_norm, 1U>{{}, randomness, sizes}, walls, bent, nested, ratio);

        const float seen = frequency_clamp(face.footprint() / size);
        const float inward = 0.5F * metal::max(1.0F - walls.width, FLT_EPSILON);
        const Dual<2> bowl = powr(1.0F - squared(1.0F - saturate(cell.face / inward)), easing) * (1.0F - spread * cell.draw.value);
        const Dual<2> mean = (1.0F - cell.covered) * ((1.0F - 0.5F * spread) / (1.0F + easing));
        const float steep = (depth * depth / (inward * inward)) * (1.0F - spread + spread * spread / 3.0F) * (2.0F * easing / (2.0F * easing - 1.0F));
        const Dual<2> hollow = (bowl * seen + mean * (1.0F - seen)) * open * (size * depth) + face.hidden(steep * open.value * open.value * (1.0F - cell.covered.value), seen);
        const Dual<2> sunk = fold(Steps<field_rows_limit>(openings.count), hollow, [&](const uint index, const Dual<2> before) {
            return max(before - openings.first[index].landed(face, turn).rise * smoothstep(0.0F, floors * size * depth, before), min(before, 0.0F));
        });

        const Dual<2> buried = saturate(sunk / (size * metal::abs(depth)));
        const auto deepened = [&](const auto reflected) { return metal::powr(metal::max(reflected, 0.0F), 1.0F + glow * buried.value); };
        const auto shaded =
            with<&metal_surface_properties::conductor>(recolored(held.surface, deepened(held.surface.base.rgb)), float4(deepened(held.surface.conductor.rgb), held.surface.conductor.a));
        return held.raised(-sunk).with<&Surface_state::surface, &Surface_state::conductor, &Surface_state::pores, &Surface_state::pore_depth>(
            shaded, held.conductor.mapped(deepened), max(held.pores, buried), max(held.pore_depth, safe_div(sunk, buried)));
    };
    return size > 0.0F && depth != 0.0F ? opened() : held;
}

#endif
