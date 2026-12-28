#pragma once

#include "finish.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/crystals.h"
#include "graphics/materials/structure/layering.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_crystal_grain {
    float mottle PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Spread of tone inside a crystal") USUAL(0.0F, 0.6F);
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between tones across the crystal, 0 for a crystal of one tone");
    float hurst PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Specks at 0, soft clouds at 1");
    float length PARAMETER(parameter_unit_one, 1.0F, 50.0F, "Distance between tones along the crystal over that across it");
    float strings PARAMETER(parameter_unit_one, -1.0F, 4.0F, "Change of tone on strings of a second phase unmixed inside the crystal");
    float width PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the crystal those strings take");
} material_crystal_grain;

typedef struct material_crystal_planes {
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between the planes, 0 for none");
    float variation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of that distance over its mean, 0 for planes in rank");
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width of an opened plane");
    float tone PARAMETER(parameter_unit_one, -1.0F, 4.0F, "Change of tone on an opened plane, darker below 0 and lighter above");
    float bend PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Wander of a plane over the distance between them, 0 for the flat planes of a cleavage");
    float turn PARAMETER(parameter_unit_radian, 0.0F, 0.5F, "Turn of the lattice from one side of a plane to the other");
} material_crystal_planes;

typedef struct material_crystal_tint {
    packed_float3 rim COLOR("Color where the crystal stopped growing, linear Rec.709");
    packed_float3 core COLOR("Color at its nucleus");
    float zoning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mean weight of the core, each crystal zoning outward from it by its own amount");
} material_crystal_tint;

typedef struct material_rock_mineral {
    material_crystal_tint body MEANING("Color of the crystal");
    float spread PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Spread of tone between crystals") USUAL(0.0F, 0.5F);
    packed_float3 free_path PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Mean free path per channel");
    float scattering PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light that scatters inside");
    material_crystal_tint luster MEANING("Color of light returned by planes inside the crystal");
    float glance PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light those planes return when they face it");
    material_crystal_grain grain;
    material_crystal_planes cleavage;
    material_crystal_planes crossing;
    float luster_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the planes that return it") USUAL(0.1F, 0.5F);
    float ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Index of refraction") USUAL(1.4F, 2.5F);
    float gloss PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness the best polish leaves") USUAL(0.02F, 0.3F);
    float softness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the wear a face takes from it");
    float rim PARAMETER(parameter_unit_one, -1.0F, 4.0F, "Change of tone where the crystal meets the next");
    float rim_width PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth of that rim");
} material_rock_mineral;

typedef struct material_rock_phase {
    material_crystal_phase growth MEANING("How its crystals grow");
    material_rock_mineral mineral MEANING("What they are made of");
} material_rock_phase;

typedef struct ROLE(substance, 0.3F) material_crystalline {
    material_rock_phase phases[material_crystal_phases];
    material_crystals growth;
    material_layering layering;
    material_variation foliation MEANING("Change of the enrichment from layer to layer");
    material_stone_finish finish;
    float banding PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Weight of the layers in the enrichment that draws minerals together, 0 for a rock without layers");
    STAGE
} material_crystalline;

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/gradient_noise.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

struct Parting {
    float opened;
    float turn;
};

struct Rock_section {
    metal_surface_properties surface;
    Dual<2> recession;
    Dual<2> buried;
    float2 glints = 0.0F;
    uint phase;
    uint key;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PARTING]

static inline auto sample_parting(const material_crystal_planes planes, const Crystallite crystal, const float3 axis, const Dual<3> mottle, const Surface_location at) -> Parting {
    const float opening = 0.5F * planes.width;
    const float mean = metal::min(safe_div(opening, planes.pitch), 0.5F);
    const auto split = [&] {
        const Lamella leaf = crystal.lamella(axis, planes.pitch, planes.variation, mottle * planes.bend, at);
        const float opened = (band_coverage(leaf.contact, opening)).value * metal::saturate(0.5F + 2.0F * mottle.value);
        return Parting{metal::mix(mean, opened, leaf.resolved), leaf.resolved * planes.turn * (float(leaf.index & 1) - 0.5F)};
    };
    return planes.pitch > 0.0F && crystal.reach > 0.0F ? split() : Parting{mean, 0.0F};
}

// --- [CRYSTAL_SECTIONS]

static inline auto sample_crystal_section(
    const material_rock_phase phase, const Crystallite crystal, const Surface_location at, const metal_surface_properties blank, const material_stone_finish finish, const Stone_tool& tool)
    -> Rock_section {
    constexpr uint tone_octaves = 4U;
    const auto mineral = phase.mineral;
    const float pixel = at.footprint();
    const bool distinct = crystal.reach > 0.0F;
    const float2 cores = 0.5F + (crystal.draw.zw - 0.5F) * metal::rsqrt(crystal.population);
    const material_crystal_grain grain = mineral.grain;
    const float3 stretch(safe_div(1.0F, grain.length), 1.0F, 1.0F);
    const Wander cloud = grain.pitch > 0.0F && distinct ? wander<tone_octaves>(crystal.local * stretch, grain.pitch, grain.hurst, 1.0F, pixel, crystal.key) : Wander{};
    const Dual<3> mottle(cloud.shift.x, crystal.frame * (stretch * float3(cloud.rate[0].x, cloud.rate[1].x, cloud.rate[2].x)));
    const float band = metal::max(metal::max(pixel * metal::length(mottle.slope), grain.width), FLT_MIN);
    const float strung =
        metal::mix(grain.width, metal::smoothstep(-0.5F, 0.5F, (0.5F * grain.width - metal::abs(mottle.value)) / band), distinct ? noise_visibility(pixel / metal::max(grain.pitch, FLT_MIN)) : 0.0F);
    const Parting broad = sample_parting(mineral.cleavage, crystal, float3(0.0F, 0.0F, 1.0F), mottle, at);
    const Parting cross = sample_parting(mineral.crossing, crystal, float3(0.0F, 1.0F, 0.0F), mottle, at);
    const Dual<2> edge = along(crystal.edge, at);
    const float inside = 1.0F - metal::min(safe_div(mineral.rim_width, -edge.value, 1.0F), 1.0F);
    const float rim = mineral.rim_width <= 0.0F ? 0.0F : distinct ? coverage(-edge - mineral.rim_width).value : 1.0F - inside * inside;

    const float4 tones = 1.0F + float4(mineral.cleavage.tone * broad.opened, mineral.crossing.tone * cross.opened, grain.strings * strung, mineral.rim * rim);
    const float tone = exponential_draw(mineral.spread * metal::rsqrt(crystal.population), crystal.draw.x) * metal::exp(grain.mottle * mottle.value) * tones.x * tones.y * tones.z * tones.w;
    const float inward = 1.0F - metal::saturate(crystal.arrival.value * crystal.arrival.value);
    const auto zoned = [&](const material_crystal_tint tint, const float weight) { return metal::mix(float3(tint.rim), float3(tint.core), metal::saturate(2.0F * weight * tint.zoning) * inward); };
    const float3 body = metal::saturate(zoned(mineral.body, cores.x) * tone);
    const float ior = metal::max(mineral.ior, 1.0F);
    const auto spalled = [&] { return tool.spalled(crystal.frame[2], at.normal(), along(crystal.along_axis(float3(0.0F, 0.0F, 1.0F)), at)); };
    const Stone_cut cut = tool.cut(edge, distinct, distinct && finish.fracture > 0.0F ? spalled() : Dual<2>(), mineral.softness);
    const float polish = metal::mix(finish.abraded(mineral.gloss, tool.pressure.value), 1.0F, cut.opening);

    const auto rock = with<&metal_surface_properties::base,
        &metal_surface_properties::subsurface,
        &metal_surface_properties::subsurface_radius,
        &metal_surface_properties::ior,
        &metal_surface_properties::roughness>(blank, float4(body, 1.0F), float4(body, mineral.scattering), float4(mineral.free_path, 0.0F), ior, polish);

    const Rock_section plain{.surface = rock, .recession = cut.recession, .buried = 0.0F, .phase = crystal.phase, .key = crystal.key};
    const auto lustrous = [&] {
        const float escape = ior - metal::sqrt(ior * ior - 1.0F) + mineral.luster_roughness * mineral.luster_roughness;
        const Facet planes = crystal.facet(metal::normalize(float3(broad.turn, cross.turn, 1.0F)), escape, at);
        const float steep = metal::length(metric_slope(at, planes.plane).xy);
        const float sine = metal::min(1.0F, 2.0F * ior * steep / (1.0F + steep * steep));
        const float mirrored = safe_div(sine / (1.0F + metal::sqrt(1.0F - sine * sine)), steep, ior);
        const float returned = mineral.glance * planes.seen * metal::saturate(1.0F + 2.0F * grain.mottle * mottle.value) * (1.0F - metal::max(broad.opened, cross.opened)) * (1.0F - rim);
        const float3 luster = zoned(mineral.luster, cores.y);
        const auto inner = with<&metal_surface_properties::coat,
            &metal_surface_properties::coat_ior,
            &metal_surface_properties::coat_roughness,
            &metal_surface_properties::coat_darkening,
            &metal_surface_properties::specular,
            &metal_surface_properties::conductor,
            &metal_surface_properties::edge,
            &metal_surface_properties::roughness>(rock, float4(1.0F), ior, polish, 0.0F, float4(rock.specular.rgb, 0.0F), float4(luster, 1.0F), luster, mineral.luster_roughness);
        const float area = phase.growth.habit.size * phase.growth.habit.size;
        const float density = distinct ? 0.0F : safe_div(returned, area);
        const float reflected = distinct ? 1.0F : metal::sqrt(returned);
        return returned > 0.0F ? with<&Rock_section::surface, &Rock_section::buried, &Rock_section::glints>(
                                     plain, phase_mixed(rock, inner, returned), planes.plane * (mirrored * reflected), density * float2(1.0F, mineral.luster_roughness * mineral.luster_roughness))
                               : plain;
    };
    return mineral.glance > 0.0F ? lustrous() : plain;
}

// --- [MINERAL_PHASES]

inline auto material_crystalline::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location at = held.stock;
    const auto banded = [&] {
        const Layer deposit = layering.graded_layer(restored(layering, at), foliation);
        return Crystal_setting{deposit.normal, banding * log(max(deposit.grade[0], FLT_EPSILON)), fabric_pole(layering.inclination, layering.azimuth)};
    };
    const Stone_tool tool = Stone_tool::on(finish, held);
    const Rock_section bare{.surface = held.surface, .recession = {}, .buried = 0.0F, .phase = held.constituent, .key = 0U};
    const Rock_section rock = grown<3, material_crystal_phases>(
        growth,
        [&](const uint index) { return phases[index].growth; },
        at,
        banding > 0.0F ? banded() : fabric_setting(growth),
        bare,
        [&](const Rock_section before, const Crystallite crystal, const Dual<2> share) {
            const Rock_section next = sample_crystal_section(phases[crystal.phase], crystal, at, held.surface, finish, tool);
            const Rock_section most = share.value > 0.5F ? next : before;
            return share.value < 1.0F ? with<&Rock_section::surface, &Rock_section::recession, &Rock_section::buried, &Rock_section::glints>(most,
                                            phase_mixed(before.surface, next.surface, share.value),
                                            mix(before.recession, next.recession, share),
                                            mix(before.buried, next.buried, share),
                                            metal::mix(before.glints, next.glints, share.value))
                                      : next;
        });
    const Surface_state faced = finish.dressed(held.with<&Surface_state::surface, &Surface_state::constituent>(rock.surface, rock.phase), rock.recession, finish.relief);
    const float density = faced.glint_density + rock.glints.x;
    const float power = faced.glint_density * faced.glint_roughness * faced.glint_roughness + rock.glints.y;
    return faced.with<&Surface_state::height, &Surface_state::element, &Surface_state::glint_density, &Surface_state::glint_roughness>(
        faced.height + rock.buried, held.element ^ rock.key, density, metal::sqrt(safe_div(power, density)));
}

#endif
