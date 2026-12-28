#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/coatings/flake_pigments.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.1F) SUBJECT(color) material_compound {
    material_constituent body MEANING("Resin or rubber with its fillers and pigment, its roughness what a polished mold leaves");
    shading_pigment_share_rows pigments MEANING("Pigments stirred into it, each by its share of the volume");
    float haze PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the reflection a wider lobe takes, as fillers and crystallites below the face scatter it");
    float haze_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of that lobe between the roughness and 1");
    float diffuse_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Flattening of the body's falloff, as fillers at a matte face turn light back");
    material_flakes flakes MEANING("Metal or pearl flakes stirred into the resin, seen through its face");
    STAGE
} material_compound;

typedef struct ROLE(finish, 0.05F) SUBJECT(pattern) material_foaming {
    float size PARAMETER(
        parameter_unit_meter, 0.0F, 1.0F, "Distance from one cell a cut opens to the next, across the direction the foam rose in, 0 for none. Cells are solid, so a deeper cut opens others")
        USUAL(0.0003F, 0.02F);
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
    float flattened PARAMETER(
        parameter_unit_one, 0.0F, 8.0F, "Length cells gain along that skin over their thickness as they near it, as the foam packed against a cold mold, 0 for cells that keep their form")
        USUAL(0.0F, 2.0F);
    uint32_t severed PARAMETER(parameter_unit_one, 0, 1, "1 where a blade went through the cells, each open down to its far wall as far as the depth stated, 0 for hollows of the section stated");
    float glow PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Further times light meets the walls of the deepest cells before it leaves") USUAL(0.0F, 2.0F);
    uint32_t seed SEED("Draw of the cells");
    STAGE
} material_foaming;

typedef struct ROLE(wear, 0.5F) SUBJECT(age) material_stress_whitening {
    material_marks marks MEANING("Places something pressed in, none at a share of 0");
    float wall PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Thickness of the wall that bends") USUAL(0.001F, 0.004F);
    float yield_strain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Bending strain at which voids open in the plastic") USUAL(0.01F, 0.05F);
    float scattering PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Light those voids scatter at twice that strain over what the sound body does, 0 for none") USUAL(0.0F, 8.0F);
    STAGE
} material_stress_whitening;

typedef struct ROLE(wear, 0.2F) SUBJECT(age) material_bloom {
    packed_float3 color COLOR("Color of the wax, sulfur or plasticizer that rose to the face, linear Rec.709");
    float hiding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the body it hides, 0 changing the shine alone");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the bloomed face");
    float cover PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mean share of the face it takes, 0 for none, worn places keeping none");
    float patch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between thick places, 0 for an even film") USUAL(0.01F, 0.2F);
    float contrast PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Standard deviation of the logarithm of that share between places");
    uint32_t seed SEED("Draw of the bloom");
    STAGE
} material_bloom;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COMPOUND]

[[gnu::always_inline]] inline auto material_compound::operator()(const Surface_state held) const -> Surface_state {
    const auto face = hazed(with<&shading_surface_properties::diffuse_roughness>(body.pigmented(pigments).surface(held.surface), diffuse_roughness), haze, haze_spread);
    const Surface_state plain = held.with<&Surface_state::surface, &Surface_state::color_ior, &Surface_state::soaked, &Surface_state::conductor, &Surface_state::hardness>(
        face, pigments.count > 0U ? body.index() : 1.0F, graphics::shading::Soaked_face{}, Band_spectrum(), body.resistance(held.hardness));
    const auto flaked = [&]() __attribute__((always_inline)) {
        const Surface_state laden = flakes.over(plain, held.stock, 1.0F);
        return laden.with<&Surface_state::surface>(
            with<&shading_surface_properties::haze>(overlaid(laden.surface, float3(1.0F), body.index(), body.roughness, 0.0F), shading_surface_properties_dielectric.haze));
    };
    return flakes.cover > 0.0F ? flaked() : plain;
}

// --- [FOAM]

[[gnu::always_inline]] inline auto material_foaming::operator()(const Surface_state held) const -> Surface_state {
    const auto opened = [&]() __attribute__((always_inline)) {
        constexpr float floors = 0.5F;
        constexpr float level = 0.99F;
        const float3 outward = held.site.normal();
        const float3 normal = held.stock.normal();
        const float alignment = metal::dot(outward, normal);
        const Dual<2> below = max(alignment < level ? held.site.along(outward) - held.stock.along(outward) : held.surroundings.worn, 0.0F);
        const Dual<2> released = skin > 0.0F ? -expm1(below * (-1.0F / skin)) : Dual<2>();
        const Dual<2> open = 1.0F - (1.0F - released) * closing;

        const metal::float3x3 rising = lay_axes(turn, stretch);
        const float compression = skin > 0.0F ? flattened * (1.0F - released.value) : 0.0F;
        const float3 axis = rising * (normal + outward * (alignment * compression)) * -cut_spacing;
        const Surface_location risen = rising * held.stock.moved(-outward, released * (skin * flattened));
        const auto solid = placed(risen.coordinates(), branch(seed, 0U));
        const auto even = solid.repeating(risen.tile(), float3(size / cut_spacing));
        const auto bent = irregularity > 0.0F ? even.moved(even.at + gradient_noise(branch(seed, 1U)).vector(0.5F * irregularity)(even)) : even;
        const Cell_walls stated{wall, wall_spread, corner};
        const Cell_walls walls = open.value < 1.0F ? stated.covering(1.0F - open.value * (1.0F - stated.share(sizes)), sizes) : stated;
        const float seen = frequency_clamp(risen.footprint() / size);
        const auto coverage = [&](const float extra) {
            const float share = with<&Cell_walls::width>(walls, metal::min(1.0F, walls.width + extra)).share(sizes);
            return ratio > 0.0F && nested > 0U ? metal::powr(share, float(nested + 1U)) : share;
        };
        const bool severed_cell = severed > 0U && depth > 0.0F;
        const auto cell =
            seen > 0.0F ? walled(Cells<Euclidean_norm, 1U>{{}, randomness, sizes}, walls, bent, nested, ratio, severed_cell ? axis : float3(0.0F)) : Walled_cell<2>{0.0F, coverage(0.0F), 0.5F};
        const Dual<2> scatter = grain_deviation(risen, size, seen, coverage(0.0F), branch(seed, 2U));
        const auto cut = [&] {
            constexpr float rim = 0.08F;
            constexpr float slope_share MEANING("Fraction of the squared rim slope left by rounded corners and sloping floors, estimated on cuts through the cells") = 0.67F;
            const float rate = metal::length(axis);
            const float floor = metal::min(depth, metal::max(safe_div(1.0F, rate) - 0.5F * walls.width, 0.0F));
            const float mean = (1.0F - coverage(rim)) * floor * (1.0F - 0.5F * (walls.width + floor) * rate);
            const float square = floor * floor * (1.0F - (0.5F * walls.width + (2.0F / 3.0F) * floor) * rate);
            const float power = slope_share * (coverage(2.0F * rim) - coverage(0.0F)) * square / (rim * rim);
            const Dual<2> relief = min(cell.depth, depth) * saturate(cell.face / rim);
            const float spread_depth = metal::sqrt(metal::fdim((1.0F - coverage(rim)) * square, mean * mean));
            return min(max(relief * seen + mean * (1.0F - seen) + spread_depth * scatter, 0.0F), depth) * size + risen.unresolved_slopes(power, seen);
        };
        const auto molded = [&] {
            const float inward = 0.5F * metal::max(1.0F - walls.width, FLT_EPSILON);
            const Dual<2> bowl = powr(1.0F - squared(1.0F - saturate(cell.face / inward)), easing) * (1.0F - spread * cell.draw.value);
            const Dual<2> mean = (1.0F - cell.covered) * ((1.0F - 0.5F * spread) / (1.0F + easing));
            const float steep = (depth * depth / (inward * inward)) * (1.0F - spread + spread * spread / 3.0F) * (2.0F * easing / (2.0F * easing - 1.0F));
            const float square = (1.0F - cell.covered.value) * (1.0F - spread + spread * spread / 3.0F) / (1.0F + 2.0F * easing);
            return saturate(bowl * seen + mean * (1.0F - seen) + scatter * metal::sqrt(metal::fdim(square, mean.value * mean.value))) * (size * depth)
                   + risen.unresolved_slopes(steep * (1.0F - cell.covered.value), seen);
        };
        const Dual<2> hollow = (severed_cell ? cut() : molded()) * open;

        const Surface_location face =
            (metal::transpose(graphics::shading::basis(outward, float3(1.0F, 0.0F, 0.0F))) * held.site).shifted(float3(cell.draw.value, metal::fract(cell.draw.value * 0x1p12F), 0.0F));
        const Dual<2> sunk = fold(Steps<field_rows_limit>(openings.count), hollow, [&](const uint index, const Dual<2> before) __attribute__((always_inline)) {
            return max(before - openings.first[index].landed(face, turn).rise * smoothstep(0.0F, floors * size * depth, before), min(before, 0.0F));
        });

        const Dual<2> buried = saturate(sunk / (size * metal::abs(depth)));
        const auto deepened = [&](const auto reflected) { return metal::powr(metal::max(reflected, 0.0F), 1.0F + glow * buried.value); };
        const auto shaded =
            with<&shading_surface_properties::conductor>(recolored(held.surface, deepened(held.surface.base.rgb)), float4(deepened(held.surface.conductor.rgb), held.surface.conductor.a));
        return held.raised(-sunk).with<&Surface_state::surface, &Surface_state::conductor, &Surface_state::pores, &Surface_state::pore_depth>(
            shaded, held.conductor.mapped(deepened), max(held.pores, buried), max(held.pore_depth, safe_div(sunk, buried)));
    };
    return size > 0.0F && depth != 0.0F ? opened() : held;
}

// --- [STRESS]

[[gnu::always_inline]] inline auto material_stress_whitening::operator()(const Surface_state held) const -> Surface_state {
    const auto pressed = [&]() __attribute__((always_inline)) {
        const Dual<2> bent = marks.landed(held.site).rise;
        const auto curvature = metric_relief(held.site, bent).curvature;
        const float mean = 0.5F * (curvature[0][0] + curvature[1][1]);
        const float spread = metal::length(float2(0.5F * (curvature[0][0] - curvature[1][1]), 0.5F * (curvature[0][1] + curvature[1][0])));
        const float strain = 0.5F * wall * (metal::abs(mean) + spread);
        const float voided = yield_strain > 0.0F ? smootherstep(yield_strain, 2.0F * yield_strain, strain) : float(strain > 0.0F);
        return held.with<&Surface_state::surface>(turbid(held.surface, scattering * voided)).raised(bent);
    };
    return marks.active() ? pressed() : held;
}

// --- [BLOOM]

[[gnu::always_inline]] inline auto material_bloom::operator()(const Surface_state held) const -> Surface_state {
    const auto risen = [&]() __attribute__((always_inline)) {
        const float variation = patch * contrast > 0.0F ? rough(held.site, patch_wavelength * patch, brownian, seed).value : 0.0F;
        const float retained = patch > 0.0F ? 1.0F / surface_tone(held, patch, -safe_div(held.recess.value, patch), contrast, variation) : 1.0F;
        const float share = metal::saturate(cover * retained) * (1.0F - held.wear);
        const shading_surface_properties host = held.surface;
        const auto dull = with<&shading_surface_properties::roughness, &shading_surface_properties::haze_roughness, &shading_surface_properties::coat_roughness>(
            host, mixed_roughness(roughness, host.roughness, host.coat.a), metal::max(host.haze_roughness, roughness), roughness);
        return held.replaced(phase_mixed(dull, dielectric_surface(float3(color), roughness), hiding), share, held.constituent, 0.0F, held.color_ior_beside(1.0F, 0.0F, hiding))
            .with<&Surface_state::deposit>(metal::max(held.deposit, share * hiding));
    };
    return cover > 0.0F ? risen() : held;
}

#endif
