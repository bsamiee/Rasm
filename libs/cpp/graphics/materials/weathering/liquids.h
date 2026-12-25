#pragma once

#include "../../shading/pigment.h"
#include "../structure/solids.h"

// --- [VALUES] --------------------------------------------------------------------------

typedef enum material_liquid_constituent : uint32_t { material_liquid_constituent_liquid = material_solid_constituents, material_liquid_constituent_foam } material_liquid_constituent;

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_foam {
    simd_float4 color MEANING("Color of a dry raft of bubbles, linear Rec.709, and the share of light it turns back");
    float amount PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the liquid a raft covers at its edge, 0 for none");
    float parting PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Deviation of the logarithm of that share between places") USUAL(0.0F, 1.5F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Depth of liquid by which rafts have parted, 0 keeping them everywhere alike");
    float raft PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of a raft") USUAL(0.02F, 1.0F);
    float hole PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Size of the largest hole in the lace a raft breaks into") USUAL(0.005F, 0.1F);
    float bubble PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Diameter of the largest bubbles") USUAL(0.0005F, 0.01F);
    uint32_t seed MEANING("Draw of the rafts");
} material_foam;

typedef struct material_liquid {
    material_medium body;
    material_foam foam;
    float level PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Height the liquid stands at over the same zero as the ground, adding to what flowed there");
    float film PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Film left on ground above that level") USUAL(0.0F, 0.0002F);
    packed_float2 ripple PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Height and width of the waves on it, 0 for a still one");
    float contact PARAMETER(parameter_unit_radian, 0.0F, 1.57F, "Angle its edge meets the ground at");
    float capillary PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height surface tension lifts its edge over, 0.0027 for water");
    float rise PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Height above the level that pores draw it to") USUAL(0.0F, 0.1F);
    float porosity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the ground's light that passes through its pores, which a liquid darkens");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of its face");
    uint32_t seed MEANING("Draw of the waves");
    STAGE
} material_liquid;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto rafted(const material_foam foam, const Surface_state wet, const float depth) -> Surface_state {
    struct Lace {
        float wall;
        Dual<2> rise;
    };

    const Surface_location at = wet.site;
    const float pixel = at.footprint();
    const auto floating = [&] {
        const Wander parted = wander(at.point, foam.raft, 0.5F, 1.0F, pixel, branch(foam.seed, 4U));
        const float dense = foam.amount * (foam.reach > 0.0F ? metal::exp(-depth / foam.reach) : 1.0F) * uneven(at.point, foam.raft, 0.5F, foam.parting, pixel, branch(foam.seed, 1U));
        const Surface_location bent{at.point + 0.15F * foam.raft * float3(parted.shift.yz, 0.0F), at.dx, at.dy};
        const Lace lace = strewn(bent, foam.hole, Steps<2U>(), branch(foam.seed, 2U), Lace{1.0F, Dual<2>(0.0F)}, [&](const Scattered_place place, const Lace over) {
            const float radius = 0.5F * foam.hole * metal::sqrt(place.form.x) * metal::saturate(1.5F * (1.0F - dense));
            return Lace{metal::min(over.wall, 1.0F - coverage(length(place.across, place.along) - radius, 0.1F * radius).value), over.rise};
        });
        const Lace domes = strewn(at, foam.bubble, Steps<2U>(), branch(foam.seed, 3U), lace, [&](const Scattered_place place, const Lace over) {
            const float radius = 0.5F * foam.bubble * metal::mix(0.2F, 1.0F, place.form.x * place.form.x);
            const Dual<2> across = length(place.across, place.along);
            const float inside = radius * radius - across.value * across.value;
            const float height = metal::sqrt(metal::max(inside, pixel * pixel));
            return Lace{over.wall, inside > 0.0F ? max(over.rise, across.mapped(height, -across.value / height)) : over.rise};
        });
        const float raft = metal::smoothstep(0.35F, 0.65F, dense) * domes.wall;
        const float seen = noise_visibility(pixel / foam.bubble);
        const Surface_state covered = wet.replaced(dielectric_surface(foam.color.rgb, 0.5F), raft * foam.color.a, material_liquid_constituent_foam);
        return covered.with<&Surface_state::coat>(covered.coat + domes.rise * (seen * raft));
    };
    return foam.amount > 0.0F && depth > 0.0F ? floating() : wet;
}

inline auto material_liquid::operator()(const Surface_state held) const -> Surface_state {
    constexpr float wave_hurst = 1.0F;
    constexpr float saturated = 0.6F;
    const Dual<2> water = held.surroundings.water;
    const Dual<2> above = held.coat - level;
    const Dual<2> ground = water.value > 0.0F ? min(above, 0.0F) - water : above;
    const float steepness = metal::length(inclination(ground, held.site));
    const float lifted = 2.0F * capillary * metal::sin(0.5F * (metal::atan(steepness) - contact));
    const Dual<2> meniscus = exp(min((ground - lifted) * (1.0F / metal::max(capillary * steepness, FLT_EPSILON)), 0.0F)) * lifted;
    const Dual<2> standing = meniscus - ground;
    const Dual<2> waves = swelled(held.site, 0.0F, float2(ripple), wave_hurst, seed) * saturate(standing * safe_div(0.5F, ripple.x));
    const Dual<2> depth = max(standing + waves, film);
    const bool flooded = standing.value > film;
    const float damp = flooded ? 1.0F : rise > 0.0F ? 1.0F - metal::smoothstep(saturated, 1.0F, ground.value / rise) : 0.0F;
    const Surface_state soaked = held.with<&Surface_state::surface, &Surface_state::moisture>(porosity * damp > 0.0F ? wetted(held.surface, porosity, damp, body.ior) : held.surface, metal::max(held.moisture, damp));
    const auto poured = [&] {
        const float3 absorption = 2.0F * float3(body.absorption);
        const float3 scattering = transport_share * (1.0F - body.asymmetry) * float3(body.scattering);
        const float3 deep = deep_reflectance(absorption, scattering);
        const float hidden = metal::dot(safe_div(layer_reflectance(absorption * depth.value, scattering * depth.value, float3(0.0F)), deep), float3(1.0F / 3.0F));
        const auto beheld = [&](const metal_surface_properties bed, const float3 passed) { return overlaid(bed, passed, body.ior, roughness, depth.value); };
        const auto liquid = phase_mixed(beheld(soaked.surface, metal::exp(-absorption * depth.value)), beheld(dielectric_surface(deep, 1.0F), float3(1.0F)), hidden);
        const Dual<2> top = held.coat + depth;
        const Surface_state wet = soaked.with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::coat>(
            phase_mixed(soaked.surface, liquid, film > 0.0F ? 1.0F : coverage(-depth).value), flooded ? uint(material_liquid_constituent_liquid) : held.constituent, flooded ? Dual<2>(top.value, top.slope) : top);
        return rafted(foam, wet, standing.value);
    };
    return depth.value > 0.0F ? poured() : soaked;
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_foam material_foam_surf = {.color = {0.86F, 0.88F, 0.88F, 0.95F}, .amount = 0.95F, .parting = 0.8F, .reach = 0.02F, .raft = 0.35F, .hole = 0.05F, .bubble = 0.004F};

PRESET material_liquid material_liquid_puddle = {.body = material_medium_water, .level = 0.002F, .film = 2.0e-5F, .ripple = {2.0e-5F, 0.03F}, .contact = 0.35F, .capillary = 0.0027F, .rise = 0.012F, .porosity = 0.35F};
PRESET material_liquid material_liquid_pool = {.body = material_medium_water, .level = 1.2F, .ripple = {0.012F, 0.4F}, .contact = 0.35F, .capillary = 0.0027F, .rise = 0.05F, .porosity = 0.1F};
PRESET material_liquid material_liquid_pond = {.body = {.absorption = {0.55F, 0.28F, 0.9F}, .scattering = {1.6F, 2.0F, 1.4F}, .ior = 1.3334F, .dispersion = 0.0179F}, .level = 0.3F, .ripple = {0.004F, 0.25F}, .contact = 0.35F, .capillary = 0.0027F, .rise = 0.04F, .porosity = 0.35F};
PRESET material_liquid material_liquid_shore = {.body = {.absorption = {0.35F, 0.07F, 0.05F}, .scattering = {1.2F, 1.3F, 1.3F}, .ior = 1.34F, .dispersion = 0.0179F}, .foam = material_foam_surf, .level = 0.01F, .film = 1.0e-4F, .ripple = {0.002F, 0.15F}, .contact = 0.35F, .capillary = 0.0027F, .rise = 0.03F, .porosity = 0.4F};
PRESET material_liquid material_liquid_epoxy = {.body = {.absorption = {95.0F, 20.0F, 6.0F}, .scattering = {25.0F, 25.0F, 25.0F}, .ior = 1.55F, .dispersion = 0.028F}, .level = 0.002F, .ripple = {4.0e-5F, 0.09F}, .contact = 0.7F, .capillary = 0.0019F, .porosity = 0.25F, .roughness = 0.03F};
