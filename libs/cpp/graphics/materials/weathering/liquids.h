#pragma once

#include "../../shading/pigment.h"
#include "../structure/solids.h"

// --- [VALUES] --------------------------------------------------------------------------

typedef enum material_liquid_constituent : uint32_t { material_liquid_constituent_liquid = material_solid_constituents, material_liquid_constituent_foam } material_liquid_constituent;

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_foam {
    simd_float4 color MEANING("Color of a dry raft of bubbles, linear Rec.709, and the share of light it turns back");
    float amount PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the liquid a raft covers at its edge, 0 for none");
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

static inline auto soaked(const metal_surface_properties dry, const float index, const float share) -> metal_surface_properties {
    const float returned = mean_dielectric_fresnel(1.0F / index);
    const auto darkened = [&](const float3 color) { return metal::mix(color, (1.0F - returned) * color / (1.0F - returned * color), share); };
    auto surface = dry;
    surface.base.rgb = darkened(dry.base.rgb);
    surface.subsurface.rgb = darkened(dry.subsurface.rgb);
    surface.diffuse_roughness *= 1.0F - share;
    return surface;
}

static inline auto rafted(const material_foam foam, const Surface_state wet, const float depth) -> Surface_state {
    struct Lace {
        float wall;
        Dual<2> rise;
    };

    const Surface_location at = wet.site;
    const float pixel = at.footprint();
    const auto floating = [&] {
        const Wander parted = wander(at.point, foam.raft, 0.5F, 1.0F, pixel, branch(foam.seed, 1U));
        const float dense = foam.amount * (foam.reach > 0.0F ? metal::exp(-depth / foam.reach) : 1.0F) * lognormal(1.0F, parted.shift.x);
        const Surface_location bent{at.point + 0.15F * foam.raft * float3(parted.shift.yz, 0.0F), at.dx, at.dy};
        const Lace lace = strewn(bent, foam.hole, 2U, branch(foam.seed, 2U), Lace{1.0F, Dual<2>(0.0F)}, [&](const Scattered_place place, const Lace over) {
            const float radius = 0.6F * foam.hole * metal::sqrt(place.form.x) * metal::saturate(1.5F * (1.0F - dense));
            return Lace{metal::min(over.wall, 1.0F - coverage(length(place.across, place.along) - radius, 0.1F * radius).value), over.rise};
        });
        const Lace domes = strewn(at, foam.bubble, 2U, branch(foam.seed, 3U), lace, [&](const Scattered_place place, const Lace over) {
            const float radius = 0.5F * foam.bubble * metal::mix(0.2F, 1.0F, place.form.x * place.form.x);
            const Dual<2> across = length(place.across, place.along);
            const float inside = radius * radius - across.value * across.value;
            const float height = metal::sqrt(metal::max(inside, FLT_MIN));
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
    const Dual<2> waves = swelled(held.site, 0.0F, float2(ripple), seed);
    const Dual<2> standing = max(Dual<2>(level) - held.coat, 0.0F) + held.surroundings.water;
    const Dual<2> clinging = capillary > 0.0F ? exp((Dual<2>(level) - held.coat) * (1.0F / capillary)) * (capillary * metal::cos(contact)) : Dual<2>(0.0F);
    const bool flooded = standing.value > 0.0F;
    const Dual<2> depth = flooded ? max(standing + waves + capillary * metal::cos(contact) * metal::exp(-standing.value / metal::max(capillary, FLT_MIN)), film) : max(film > 0.0F ? min(clinging, capillary) + film : min(clinging, capillary), 0.0F);
    const float above = held.coat.value - level;
    const float damp = flooded ? 1.0F : rise > 0.0F ? metal::smoothstep(1.0F, 0.6F, above / rise) : 0.0F;
    const Surface_state ground = held.with<&Surface_state::surface, &Surface_state::moisture>(soaked(held.surface, body.ior, porosity * damp), metal::max(held.moisture, damp));
    const auto poured = [&] {
        const float3 absorption(body.absorption);
        const float3 scattering = (1.0F - body.asymmetry) * float3(body.scattering);
        const float reference = metal::max(depth.value, FLT_MIN);
        const float hidden = 1.0F - metal::exp(-2.0F * reference * metal::dot(scattering, float3(1.0F / 3.0F)));
        const auto murky = phase_mixed(ground.surface, dielectric_surface(deep_reflectance(absorption, scattering), 1.0F), hidden);
        auto surface = murky;
        surface.coat = float4(metal::exp(-2.0F * absorption * reference) * metal::mix(float3(1.0F), murky.coat.rgb, murky.coat.a), 1.0F);
        surface.coat_ior = body.ior;
        surface.coat_roughness = roughness;
        surface.coat_anisotropy = 0.0F;
        surface.coat_darkening = 1.0F;
        surface.coat_thickness = reference;
        const Dual<2> top = held.coat + depth;
        const auto leveled = [&] { return Dual<2>(top.value, waves.slope + held.surroundings.water.slope + held.height.slope * float(!flooded)); };
        const Surface_state wet = ground.with<&Surface_state::surface, &Surface_state::constituent>(phase_mixed(ground.surface, surface, coverage(Dual<2>(film) * 0.5F - depth).value), flooded ? uint(material_liquid_constituent_liquid) : held.constituent)
                                      .with<&Surface_state::coat>(flooded ? leveled() : top);
        return rafted(foam, wet, standing.value);
    };
    return depth.value > 0.0F ? poured() : ground;
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_foam material_foam_surf = {.color = {0.86F, 0.88F, 0.88F, 0.95F}, .amount = 0.9F, .reach = 0.02F, .raft = 0.35F, .hole = 0.05F, .bubble = 0.004F};

PRESET material_liquid material_liquid_puddle = {.body = material_medium_water, .level = 0.002F, .film = 2.0e-5F, .ripple = {2.0e-5F, 0.03F}, .contact = 0.35F, .capillary = 0.0027F, .rise = 0.012F, .porosity = 0.8F};
PRESET material_liquid material_liquid_pool = {.body = material_medium_water, .level = 1.2F, .ripple = {0.012F, 0.4F}, .contact = 0.35F, .capillary = 0.0027F, .rise = 0.05F, .porosity = 0.3F};
PRESET material_liquid material_liquid_pond = {.body = {.absorption = {0.55F, 0.28F, 0.9F}, .scattering = {1.6F, 2.0F, 1.4F}, .ior = 1.3334F, .dispersion = 0.0179F}, .level = 0.3F, .ripple = {0.004F, 0.25F}, .contact = 0.35F, .capillary = 0.0027F, .rise = 0.04F, .porosity = 0.8F};
PRESET material_liquid material_liquid_shore = {.body = {.absorption = {0.35F, 0.07F, 0.05F}, .scattering = {1.2F, 1.3F, 1.3F}, .ior = 1.34F, .dispersion = 0.0179F}, .foam = material_foam_surf, .level = 0.01F, .film = 1.0e-4F, .ripple = {0.002F, 0.15F}, .contact = 0.35F, .capillary = 0.0027F, .rise = 0.03F, .porosity = 0.9F};
PRESET material_liquid material_liquid_epoxy = {.body = {.absorption = {95.0F, 20.0F, 6.0F}, .scattering = {25.0F, 25.0F, 25.0F}, .ior = 1.55F, .dispersion = 0.028F}, .level = 0.002F, .ripple = {4.0e-5F, 0.09F}, .contact = 0.7F, .capillary = 0.0019F, .porosity = 0.6F, .roughness = 0.03F};
