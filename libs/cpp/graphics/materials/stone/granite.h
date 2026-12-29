#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/crystals.h"
#include "graphics/materials/structure/layering.h"
#include "rock.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/flakes.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/surfaces/sheets.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) material_crystal_grain {
    float mottle PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Spread of tone inside a crystal") USUAL(0.0F, 0.6F);
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between tones across the crystal, 0 for a crystal of one tone");
    float hurst PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Specks at 0, soft clouds at 1");
    float length PARAMETER(parameter_unit_one, 1.0F, 50.0F, "Distance between tones along the crystal over that across it");
    float strings PARAMETER(parameter_unit_one, -1.0F, 4.0F, "Change of tone on strings of a second phase unmixed inside the crystal");
    float width PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the crystal those strings take");
} material_crystal_grain;

typedef struct SUBJECT(relief) material_crystal_planes {
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between the planes, 0 for none");
    float variation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of that distance over its mean, 0 for planes in rank");
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width of an opened plane");
    float tone PARAMETER(parameter_unit_one, -1.0F, 4.0F, "Change of tone on an opened plane, darker below 0 and lighter above");
    float bend PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Wander of a plane over the distance between them, 0 for the flat planes of a cleavage");
    float turn PARAMETER(parameter_unit_radian, 0.0F, 0.5F, "Turn of the lattice from one side of a plane to the other");
} material_crystal_planes;

typedef struct SUBJECT(color) material_crystal_tint {
    packed_float3 rim COLOR("Color where the crystal stopped growing, linear Rec.709");
    packed_float3 core COLOR("Color at its nucleus");
    float zoning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mean weight of the core, each crystal zoning outward from it by its own amount");
} material_crystal_tint;

typedef struct SUBJECT(color) material_granite_mineral {
    material_constituent body MEANING("Substance of the crystal, in the color of its rim");
    packed_float3 core COLOR("Color at its nucleus");
    float zoning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mean weight of that color, each crystal zoning outward from it by its own amount");
    float spread PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Spread of tone between crystals") USUAL(0.0F, 0.5F);
    material_crystal_tint luster MEANING("Color of light returned by planes inside the crystal");
    float glance PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light those planes return when they face it");
    material_crystal_grain grain;
    material_crystal_planes cleavage;
    material_crystal_planes crossing;
    float luster_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the planes that return it") USUAL(0.1F, 0.5F);
    float rim PARAMETER(parameter_unit_one, -1.0F, 4.0F, "Change of tone where the crystal meets the next");
    float rim_width PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth of that rim");
} material_granite_mineral;

typedef struct material_granite_phase {
    material_crystal_phase growth MEANING("How its crystals grow");
    material_granite_mineral mineral MEANING("What they are made of");
} material_granite_phase;

typedef struct ROLE(substance, 0.3F) SUBJECT(pattern) material_granite {
    material_slabs slabs;
    material_flow_rows motions MEANING("Motions of the rock after it grew, oldest first");
    material_vein_rows veins MEANING("Aplite, quartz and healed joints that cross the grown rock, oldest first. One can end on the sheets of the eight youngest generations before it");
    material_granite_phase phases MEANING("Minerals in the order they grew")[material_crystal_phases];
    material_crystals growth;
    float banding PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Weight of the layers in the enrichment that draws minerals together, 0 for a rock without layers");
    material_layering layering;
    material_variation foliation MEANING("Change of the enrichment from layer to layer");
    material_cloud zones MEANING("Regions of stronger and weaker foliation in the same block");
    material_cloud mottle MEANING("Mineral enrichment stretching along the fabric independently of the bands");
    STAGE
} material_granite;

#ifdef __METAL_VERSION__

struct Crystal_section {
    shading_surface_properties surface;
    Dual<2> cleavage;
    float2 hardness MEANING("Mohs over 10, and its square");
    graphics::shading::Flakes flakes = {};
    uint phase;
    uint key;
    Dual<2> edge = -FLT_MAX;
    float breadth = INFINITY;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] static inline auto sample_crystal_section(const material_granite_phase& phase, const Crystallite& crystal, const Surface_location& at, const Surface_state& sawn)
    -> Crystal_section {
    struct Parting {
        float opened;
        float turn;
    };

    constexpr uint tone_octaves = 4U;
    const auto& mineral = phase.mineral;
    const float pixel = at.footprint();
    const bool distinct = crystal.reach > 0.0F;
    const float2 cores = 0.5F + (crystal.draw.zw - 0.5F) * metal::rsqrt(crystal.population);
    const material_crystal_grain grain = mineral.grain;
    const float3 stretch(safe_div(1.0F, grain.length), 1.0F, 1.0F);
    const auto mottled = [&]() __attribute__((always_inline)) {
        constexpr float deviation = 0.5F;
        const auto axes = metal::transpose(metal::float3x3(crystal.frame[0] * stretch.x, crystal.frame[1], crystal.frame[2]));
        const Surface_location within{crystal.local * stretch, axes * at.dx, axes * at.dy};
        return rough_volume<tone_octaves>(within, patch_wavelength * grain.pitch, grain.hurst, crystal.key).without_unresolved_variance().pulled_back(axes) * deviation;
    };
    const Dual<3> mottle = grain.pitch > 0.0F && distinct ? mottled() : Dual<3>();
    const auto strings = [&] {
        const float band = metal::max(pixel * metal::length(mottle.slope), grain.width);
        const float share = metal::smoothstep(-0.5F, 0.5F, (0.5F * grain.width - metal::abs(mottle.value)) / band);
        return metal::mix(grain.width, share, frequency_clamp(pixel / grain.pitch));
    };
    const float strung = distinct && grain.pitch > 0.0F && grain.width > 0.0F && grain.width < 1.0F ? strings() : grain.width;
    const auto parting = [&](const material_crystal_planes planes, const float3 axis) -> Parting {
        const float mean = metal::min(safe_div(0.5F * planes.width, planes.pitch), 0.5F);
        const auto split = [&] {
            const Lamella leaf = crystal.lamella(axis, planes.pitch, planes.variation, mottle * planes.bend, at);
            const float opened = outline_coverage(leaf.contact, planes.width).value * metal::saturate(0.5F + 2.0F * mottle.value);
            return Parting{metal::mix(mean, opened, leaf.resolved), leaf.resolved * planes.turn * (float(leaf.index & 1) - 0.5F)};
        };
        return planes.pitch > 0.0F && distinct ? split() : Parting{mean, 0.0F};
    };
    const Parting broad = parting(mineral.cleavage, float3(0.0F, 0.0F, 1.0F));
    const Parting cross = parting(mineral.crossing, float3(0.0F, 1.0F, 0.0F));
    const Dual<2> edge = along(crystal.edge, at);
    const float inside = 1.0F - metal::min(safe_div(mineral.rim_width, -edge.value, 1.0F), 1.0F);
    const float rim = mineral.rim_width <= 0.0F ? 0.0F : distinct ? shape_coverage(-edge - mineral.rim_width).value : 1.0F - inside * inside;

    const float4 tones = 1.0F + float4(mineral.cleavage.tone * broad.opened, mineral.crossing.tone * cross.opened, grain.strings * strung, mineral.rim * rim);
    const float tone = log_triangular(mineral.spread * metal::rsqrt(crystal.population), crystal.draw.x) * metal::exp(grain.mottle * mottle.value) * tones.x * tones.y * tones.z * tones.w;
    const float inward = 1.0F - metal::saturate(crystal.arrival.value * crystal.arrival.value);
    const auto zoned = [&](const material_crystal_tint tint, const float weight) { return metal::mix(float3(tint.rim), float3(tint.core), metal::saturate(2.0F * weight * tint.zoning) * inward); };
    const float3 color = metal::saturate(zoned({mineral.body.solved().color, mineral.core, mineral.zoning}, cores.x) * tone);
    const float hardness = mineral.body.resistance(sawn.hardness).value;
    const auto rock = with<&material_constituent::color>(mineral.body, packed_float3(color)).surface(sawn.surface);

    const Crystal_section plain{
        .surface = rock,
        .cleavage = distinct ? along(crystal.along_axis(float3(0.0F, 0.0F, 1.0F)), at) * metal::copysign(1.0F, metal::dot(crystal.frame[2], at.normal())) : Dual<2>(),
        .hardness = hardness * float2(1.0F, hardness),
        .phase = crystal.phase,
        .key = crystal.key,
        .edge = distinct ? edge : Dual<2>(-FLT_MAX),
        .breadth = phase.growth.habit.size
    };
    const auto lustrous = [&]() __attribute__((always_inline)) {
        const float ior = metal::max(mineral.body.index(), 1.0F);
        const float spread = roughness_variance(mineral.luster_roughness);
        const float3 planes = metal::normalize(float3(broad.turn, cross.turn, 1.0F));
        const Facet mirrors = crystal.facet(planes, ior - metal::sqrt(ior * ior - 1.0F) + metal::sqrt(spread), at);
        const float3 across = (crystal.frame * planes) * surface_axes(at);
        const float facing = distinct ? 1.0F : mirrors.seen;
        const float returned = mineral.glance * facing * metal::saturate(1.0F + 2.0F * grain.mottle * mottle.value) * (1.0F - metal::max(broad.opened, cross.opened)) * (1.0F - rim);
        const float3 flash = zoned(mineral.luster, cores.y) * returned;
        const auto lit = flashing(rock,
            flash,
            distinct ? mineral.luster_roughness : variance_roughness(metal::min(spread + metric_relief(at, mirrors.plane).slope_variance(), 1.0F)),
            distinct ? across.xy * metal::copysign(1.0F, across.z) : float2(0.0F));
        const float density = distinct ? 0.0F : safe_div(returned, phase.growth.habit.size * phase.growth.habit.size);
        return returned > 0.0F ? with<&Crystal_section::surface, &Crystal_section::flakes>(plain, lit, graphics::shading::Flakes::of(density, mineral.luster_roughness)) : plain;
    };
    return mineral.glance > 0.0F ? lustrous() : plain;
}

[[gnu::always_inline]] inline auto material_granite::operator()(const Surface_state held) const -> Surface_state {
    const Surface_state sawn = slabs(held);
    const Rock_place place = veined(motions, veins, sawn);
    const auto beneath = [&]() __attribute__((always_inline)) {
        const Surface_location& at = place.stock;
        const auto banded = [&]() __attribute__((always_inline)) {
            const Strata_point restored = layering.restored(at);
            const Layer deposit = layering.graded_layer(restored, foliation);
            const auto cloud = [&](const material_cloud patch, const uint stream) {
                const Surface_location local = restored.location();
                const float3 span = patch.size * float3(patch.stretch, 1.0F, patch.stretch);
                return self_affine<shading_octaves_limit_count>(restored.place(), local.tile(), span, patch.hurst, finest_relief, 0.0F, gradient_steepness, gradient_noise(branch(growth.seed, stream)))
                    .height;
            };
            const Dual<3> strength = zones.size * zones.contrast > 0.0F ? uneven(cloud(zones, 1U), zones.contrast) : Dual<3>(1.0F);
            const Dual<3> drift = mottle.size * mottle.contrast > 0.0F ? cloud(mottle, 2U) * mottle.contrast : Dual<3>();
            return Crystal_setting{deposit.normal, drift + strength * banding * log(max(deposit.grade[0], FLT_EPSILON)), layering.attitude()[0]};
        };
        const Crystal_section bare{.surface = sawn.surface, .hardness = sawn.hardness.value * float2(1.0F, sawn.hardness.value), .phase = sawn.constituent, .key = 0U};
        const Crystal_section rock = grown<3, material_crystal_phases>(
            growth,
            [&](const uint index) { return phases[index].growth; },
            at,
            banding > 0.0F || mottle.size * mottle.contrast > 0.0F ? banded() : growth.setting(),
            bare,
            [&](const Crystal_section before, const Crystallite crystal, const Dual<2> share) __attribute__((always_inline)) {
                const Crystal_section next = sample_crystal_section(phases[crystal.phase], crystal, at, sawn);
                const Crystal_section most = share.value > 0.5F ? next : before;
                return share.value < 1.0F
                           ? with<&Crystal_section::surface, &Crystal_section::hardness, &Crystal_section::flakes>(
                                 most, phase_mixed(before.surface, next.surface, share.value), metal::mix(before.hardness, next.hardness, share.value), before.flakes.mixed(next.flakes, share.value))
                           : next;
            });

        const Constituent_stack& above = place.above;
        const Dual<2> shown = above.exposed;
        const float veiled = 1.0F - above.shown();
        const auto walls = metal::any(above.stain != 1.0F) ? recolored(rock.surface, rock.surface.base.rgb * above.stain) : rock.surface;
        const auto surface = veiled > 0.0F ? phase_mixed(walls, above.constituent().surface(sawn.surface), veiled) : walls;
        const bool vein = veiled > 0.5F;
        const Dual<2> resistance(rock.hardness.x, 0.0F, metal::float2x2(0.0F), metal::fdim(rock.hardness.y, rock.hardness.x * rock.hardness.x));
        const float2 body = fold(Steps<material_crystal_phases>(), float2(0.0F), [&](const uint index, const float2 sum) {
            return sum + phases[index].growth.population.share * float2(phases[index].mineral.body.resistance(sawn.hardness).value, 1.0F);
        });
        return sawn
            .with<&Surface_state::surface,
                &Surface_state::color_ior,
                &Surface_state::soaked,
                &Surface_state::constituent,
                &Surface_state::element,
                &Surface_state::hardness,
                &Surface_state::body_hardness,
                &Surface_state::constituent_cleavage,
                &Surface_state::constituent_edge,
                &Surface_state::constituent_breadth,
                &Surface_state::flakes>(surface,
                1.0F,
                graphics::shading::Soaked_face{},
                vein ? uint(material_crystal_phases) : rock.phase,
                vein ? sawn.element : sawn.element ^ rock.key,
                above.hardness + (shown + above.unstated) * resistance,
                safe_div(body.x, body.y, sawn.body_hardness),
                vein ? Dual<2>() : rock.cleavage,
                vein ? above.edge : rock.edge,
                vein ? above.breadth : rock.breadth,
                sawn.flakes.added(rock.flakes.thinned(shown.value)))
            .raised(above.rise);
    };
    return place.above.open() ? beneath() : place.above.laid(sawn, uint(material_crystal_phases));
}

#endif
