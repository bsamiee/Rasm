#pragma once

#include "bed.h"
#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/materials/structure/solids.h"
#include "graphics/shading/fields/response.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/aggregates/packing.h"
#include "graphics/materials/composition.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_snow_crust {
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Thickness of the ice that sun, rain or a freezing night left on its face, 0 for none") USUAL(0.0005F, 0.01F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face it glazed");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of that ice") USUAL(0.05F, 0.5F);
    material_fractures plates MEANING("Plates a crust broke into, their filling the soft snow beneath");
} material_snow_crust;

typedef struct ROLE(substance, 1.0F) material_snow {
    material_matrix snow MEANING("Face of its grains with the specks of dirt on it, white where the snow is clean");
    material_terrain terrain MEANING("Drifts, ripples and feet, and how much the snow bears");
    material_figure hollows MEANING("Bowls sun and wind melted into it, meeting in ridges");
    material_snow_crust crust;
    material_constituent ice MEANING("Ice inside the grains, whose faces scatter light by themselves");
    field_response density PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Share of its volume that is ice, by the years since it fell") FOLLOWS(parameter_unit_year, 0.0F, 100.0F);
    field_response radius PARAMETER(parameter_unit_meter, 0.00001F, 0.01F, "Radius of the spheres of ice with as much surface as its grains, by those years")
        FOLLOWS(parameter_unit_year, 0.0F, 100.0F);
    float fall PARAMETER(parameter_unit_meter, 0.0F, 20.0F, "Depth of the snow as it fell on open, level ground") USUAL(0.01F, 0.6F);
    float age PARAMETER(parameter_unit_year, 0.0F, 100.0F, "Years since it fell, 0.003 for a day") USUAL(0.0F, 0.3F);
    float thaw PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Water that melted out of it over the water that fell, thin snow and snow over dark ground going first") USUAL(0.0F, 0.9F);
    float packed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the volume that is ice under feet and wheels") USUAL(0.4F, 0.7F);
    float leveling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the relief beneath that it fills") USUAL(0.6F, 0.95F);
    float drifting PARAMETER(parameter_unit_one, 0.0F, 10.0F, "How far wind moved it from slopes that face the wind to those behind them, along the way of its broadest crests") USUAL(0.0F, 2.0F);
    float shelter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the fall that whatever stands over the ground kept off it");
    float repose PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Steepest slope it lies on, 0 for any") USUAL(0.8F, 1.2F);
    float hoar PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Size of the crystals a clear night grew on its face, 0 for none") USUAL(0.001F, 0.012F);
    packed_float3 dirt PARAMETER(parameter_unit_per_meter, 0.0F, 10000.0F, "Light that soot, dust and soil in the fresh snow absorb per channel, gathering at the face as it melts") USUAL(0.0F, 30.0F);
    STAGE
} material_snow;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_snow::operator()(const Surface_state substrate) const -> Surface_state {
    constexpr float asymmetry = 0.89F;
    constexpr float shadow = 1.5F;
    constexpr float seam = 0.002F;
    constexpr float sunlit = 0.08F;
    constexpr float finest = 0.001F;
    constexpr float faceted = 1.2e-6F;
    constexpr float grown = 0.25F;
    const Surface_location at = substrate.stock;
    const float settled = density(age).x;
    const float grain = radius(age).x;
    const float slope = metal::length(substrate.shape(fall).slope);
    const float3 climb = surface_axes(substrate.site) * float3(substrate.shape(fall).slope, 0.0F);
    const float lee = metal::exp(-drifting * metal::dot(climb.xy, bearing(terrain.crests[0].direction)));
    const float held_on = repose > 0.0F ? 1.0F - metal::smoothstep(0.8F * metal::tan(repose), metal::tan(repose), slope) : 1.0F;
    const float open = metal::mix(1.0F, substrate.surroundings.visibility.value * substrate.local_visibility, shelter);
    const float water = fall * density(0.0F).x * lee * held_on * open;
    const float laid = water / settled;

    const Surface_state bare = substrate.with<&Surface_state::height, &Surface_state::coat, &Surface_state::wear, &Surface_state::moisture>(Dual<2>(), Dual<2>(), 0.0F, Dual<2>());
    const Terrain_shape shape = terrain.shaped(at, substrate.period, Dual<2>(snow.moisture), snow.seed);
    const Particle_bed faced = snow.formed(bare, {.standing = 1.0F - shape.traffic.pressed});
    const Dual<2> bowls = metal::all(float2(hollows.pitch) > 0.0F) ? hollows(at, branch(snow.seed, 4U)) : Dual<2>();

    const float pressed_density = metal::max(settled, packed);
    const Dual<2> solid = mix(Dual<2>(settled), Dual<2>(pressed_density), shape.traffic.pressed);
    const Dual<2> lying = max(laid + shape.rise, shape.traffic.pressed * (water / pressed_density));
    const float warmed = (1.0F - luminance(surface_color(substrate.surface))) * metal::exp(-laid / sunlit);
    const Dual<2> melted = (thaw * water * (1.0F + warmed)) / solid;
    const Dual<2> depth = max(lying - melted + bowls, 0.0F);
    const auto filled_over = [&] {
        const Dual<2> beneath = substrate.coat / depth;
        const float bend = metal::precise::tanh(beneath.value);
        const float rate = 1.0F - bend * bend;
        return substrate.coat + depth * (1.0F - leveling * beneath.mapped(bend, rate, -2.0F * bend * rate));
    };
    const auto covering = [&] {
        const Surface_state face = faced.surface();
        const Dual<2> top = filled_over() + face.height;
        const material_constituent grains = ice.solved();
        const float ice_share = solid.value;
        const float gathered = metal::clamp(lying.value / metal::max(depth.value, finest), 1.0F, 1.0F / grown / grown);
        const float3 absorption = float3(grains.absorption) * ice_share + float3(dirt) * gathered;
        const float boundaries = shadow * ice_share / grain;
        const float3 inclusions = float3(grains.scattering) * ice_share;
        const float inside = metal::dot(inclusions, float3(1.0F / 3.0F));
        const float forward = metal::mix(asymmetry, grains.asymmetry, safe_div(inside, inside + boundaries));
        const auto body = grains.attenuating(absorption, inclusions + boundaries, forward).filling(face.surface, depth.value);
        const float clear = body.transmission.a;
        const auto lit = with<&metal_surface_properties::transmission>(recolored(body, body.subsurface.rgb * face.surface.base.rgb), float4(body.transmission.rgb, 0.0F));
        const auto beneath = with<&metal_surface_properties::roughness, &metal_surface_properties::ior, &metal_surface_properties::haze>(substrate.surface, lit.roughness, lit.ior, lit.haze);
        const float whole = 1.0F - shape.traffic.pressed.value;
        const float crystal = metal::max(0.5F * hoar, grain);
        const float facets = hoar > 0.0F ? grown * whole : metal::saturate(faceted / grain) * whole;
        const auto seen = phase_mixed(phase_mixed(lit, face.surface, facets), beneath, clear);
        const float glazed = crust.thickness > 0.0F ? crust.share * whole : 0.0F;
        const auto iced = overlaid(seen, metal::exp(-2.0F * crust.thickness * float3(grains.absorption)), grains.ior, crust.roughness, crust.thickness);
        const Surface_state skin = face.with<&Surface_state::surface,
            &Surface_state::height,
            &Surface_state::coat,
            &Surface_state::pores,
            &Surface_state::moisture,
            &Surface_state::wear,
            &Surface_state::age,
            &Surface_state::glint_density,
            &Surface_state::glint_roughness>(phase_mixed(seen, iced, glazed),
            mix(top, substrate.height, clear),
            top,
            1.0F - solid,
            Dual<2>(snow.moisture),
            shape.traffic.pressed.value,
            age,
            facets / (M_PI_F * crystal * crystal),
            metal::mix(0.05F, 0.4F, snow.moisture));
        const Surface_state plated = crust.plates.network.active() ? fractured(crust.plates, skin, [](const Surface_state whole_crust) { return whole_crust; }) : skin;
        return covered(substrate, plated, shape_coverage(-depth, seam));
    };
    return depth.value > 0.0F && settled * grain > 0.0F ? covering() : substrate;
}

#endif
