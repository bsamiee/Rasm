#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../stage.h"
#include "../structure/solids.h"

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __METAL_VERSION__
constexpr constant float wind_waves = 1.0F;
#endif

typedef enum material_liquid_constituent : uint32_t { material_liquid_constituent_liquid = material_solid_constituents, material_liquid_constituent_foam } material_liquid_constituent;

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_foam {
    packed_float3 color COLOR("Color of a dry raft of bubbles, linear Rec.709");
    float returned PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light that raft turns back");
    float amount PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the liquid a raft covers at its edge, 0 for none");
    float parting PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Deviation of the logarithm of that share between places") USUAL(0.0F, 1.5F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Depth of liquid by which rafts have parted, 0 keeping them everywhere alike");
    float raft PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of a raft") USUAL(0.02F, 1.0F);
    float hole PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Size of the largest hole in the lace a raft breaks into") USUAL(0.005F, 0.1F);
    float bubble PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Diameter of the largest bubbles") USUAL(0.0005F, 0.01F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of a bubble's skin with the finer bubbles on it");
    uint32_t seed MEANING("Draw of the rafts");
#ifdef __METAL_VERSION__
    auto operator()(const Surface_state wet, const float depth) const -> Surface_state;
#endif
} material_foam;

typedef struct ROLE(wear, 1.0F) material_liquid {
    material_medium body;
    material_foam foam;
    float level PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Height the liquid stands at over the same zero as the ground, adding to what flowed there");
    float film PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Film left on ground above that level") USUAL(0.0F, 0.0002F);
    float wave PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Height of the waves on it, 0 for a still one");
    float wavelength PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Width of the longest wave");
    float contact PARAMETER(parameter_unit_radian, 0.0F, 1.57F, "Angle its edge meets the ground at");
    float capillary PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height surface tension lifts its edge over, 0.0027 for water");
    float rise PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Height above the level that pores draw it to") USUAL(0.0F, 0.1F);
    float porosity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the ground's light that passes through its pores, which a liquid darkens");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of its face");
    uint32_t seed MEANING("Draw of the waves");
    STAGE
} material_liquid;

#ifdef __METAL_VERSION__

#include "../../shading/pigment.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto submerged(const metal_surface_properties bed, const material_medium body, const float roughness, const float depth) -> metal_surface_properties {
    const float3 absorption = 2.0F * float3(body.absorption);
    const float3 scattering = transport_share * (1.0F - body.asymmetry) * float3(body.scattering);
    const float3 deep = deep_reflectance(absorption, scattering);
    const float hidden = metal::dot(safe_div(layer_reflectance(absorption * depth, scattering * depth, float3(0.0F)), deep), float3(1.0F / 3.0F));
    const auto beheld = [&](const metal_surface_properties below, const float3 passed) { return overlaid(below, passed, body.ior, roughness, depth); };
    return phase_mixed(beheld(bed, metal::exp(-absorption * depth)), beheld(dielectric_surface(deep, 1.0F), float3(1.0F)), hidden);
}

inline auto material_foam::operator()(const Surface_state wet, const float depth) const -> Surface_state {
    constexpr float ripened_area = 2.0F / 3.0F;
    const auto floating = [&] {
        const float pixel = wet.site.footprint();
        const float dense = metal::clamp(amount * metal::exp(-safe_div(depth, reach)) * uneven(wet.site.point, raft, brownian, parting, pixel, branch(seed, 1U)), FLT_EPSILON, 1.0F);
        const auto torn = [](const float wall, const Strewn<2> place) { return wall * (1.0F - coverage(length(place.local) - metal::sqrt(1.0F - place.draw.x * place.draw.x)).value); };
        const auto laced = [&] { return strewn<2>(Strewing{.share = -metal::log(dense) / ripened_area, .size = hole}, wet.site, branch(seed, 2U), 1.0F, torn, [&](const float wall, const float drawn_wall, const Strewn_level sieve) {
            return wall * metal::mix(dense, drawn_wall, sieve.seen);
        }); };
        const float lace = hole > 0.0F ? laced() : dense;
        const float packed = -metal::log(1.0F - 0.5F * M_PI_F * metal::rsqrt(3.0F));
        const auto domed = [&](const Dual<2> over, const Strewn<2> place) {
            const Dual<2> inside = 1.0F - dot(place.local, place.local);
            return inside.value > 0.0F ? max(over, sqrt(max(inside * (place.radius * place.radius), pixel * pixel))) : over;
        };
        const Dual<2> domes = strewn<2>(Strewing{.share = packed * float(bubble > 0.0F), .size = bubble, .least = 0.0F}, wet.site, branch(seed, 3U), Dual<2>(0.0F), domed, [](const Dual<2> over, const Dual<2> drawn_domes, const Strewn_level sieve) { return over + drawn_domes * sieve.seen; });
        const Surface_state covered = wet.replaced(dielectric_surface(float3(color), roughness), lace * returned, material_liquid_constituent_foam);
        return covered.with<&Surface_state::coat>(covered.coat + domes * lace);
    };
    return amount > 0.0F && depth > 0.0F ? floating() : wet;
}

inline auto material_liquid::operator()(const Surface_state held) const -> Surface_state {
    const Dual<2> water = held.surroundings.water;
    const Dual<2> above = held.coat - level;
    const Dual<2> ground = select(above, min(above, 0.0F) - water, water.value > 0.0F);
    const float steepness = metal::length(metric_slope(held.site, ground).xy);
    const float lifted = 2.0F * capillary * metal::sin(0.5F * (metal::atan(steepness) - contact));
    const Dual<2> meniscus = exp(min((ground - lifted) * (1.0F / metal::max(capillary * steepness, FLT_EPSILON)), 0.0F)) * lifted;
    const Dual<2> standing = meniscus - ground;
    const Dual<2> waves = swelled(held.site, 0.0F, material_swell{.height = wave, .width = wavelength}, wind_waves, seed) * saturate(standing * safe_div(0.5F, wave));
    const Dual<2> depth = max(standing + waves, film);
    const bool flooded = standing.value > film;
    const float damp = metal::max(float(flooded), 1.0F - smootherstep(metal::saturate(safe_div(ground.value, rise, INFINITY))));
    const Surface_state soaked = held.with<&Surface_state::surface, &Surface_state::moisture>(porosity * damp > 0.0F ? wetted(held.surface, porosity, damp, body.ior) : held.surface, metal::max(held.moisture, damp));
    const auto poured = [&] {
        const auto liquid = submerged(soaked.surface, body, roughness, depth.value);
        const Dual<2> top = held.coat + depth;
        const Surface_state wet = soaked.with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::coat>(
            phase_mixed(soaked.surface, liquid, metal::max(float(film > 0.0F), coverage(-depth).value)), flooded ? uint(material_liquid_constituent_liquid) : held.constituent, select(top, Dual<2>(top.value, top.slope), flooded));
        return foam(wet, standing.value);
    };
    return depth.value > 0.0F ? poured() : soaked;
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_foam material_foam_surf = {.color = {0.86F, 0.88F, 0.88F}, .returned = 0.95F, .amount = 0.95F, .parting = 0.8F, .reach = 0.02F, .raft = 0.35F, .hole = 0.05F, .bubble = 0.004F, .roughness = 0.5F};

PRESET material_liquid material_liquid_puddle = {.body = material_medium_water, .level = 0.002F, .film = 2.0e-5F, .wave = 2.0e-5F, .wavelength = 0.03F, .contact = 0.35F, .capillary = 0.0027F, .rise = 0.012F, .porosity = 0.35F};
PRESET material_liquid material_liquid_pool = {.body = material_medium_water, .level = 1.2F, .wave = 0.012F, .wavelength = 0.4F, .contact = 0.35F, .capillary = 0.0027F, .rise = 0.05F, .porosity = 0.1F};
PRESET material_liquid material_liquid_pond = {.body = {.absorption = {0.55F, 0.28F, 0.9F}, .scattering = {1.6F, 2.0F, 1.4F}, .ior = 1.3334F, .dispersion = 0.0179F}, .level = 0.3F, .wave = 0.004F, .wavelength = 0.25F, .contact = 0.35F, .capillary = 0.0027F, .rise = 0.04F, .porosity = 0.35F};
PRESET material_liquid material_liquid_shore = {.body = {.absorption = {0.35F, 0.07F, 0.05F}, .scattering = {1.2F, 1.3F, 1.3F}, .ior = 1.34F, .dispersion = 0.0179F}, .foam = material_foam_surf, .level = 0.01F, .film = 1.0e-4F, .wave = 0.002F, .wavelength = 0.15F, .contact = 0.35F, .capillary = 0.0027F, .rise = 0.03F, .porosity = 0.4F};
PRESET material_liquid material_liquid_epoxy = {.body = {.absorption = {95.0F, 20.0F, 6.0F}, .scattering = {25.0F, 25.0F, 25.0F}, .ior = 1.55F, .dispersion = 0.028F}, .level = 0.002F, .wave = 4.0e-5F, .wavelength = 0.09F, .contact = 0.7F, .capillary = 0.0019F, .porosity = 0.25F, .roughness = 0.03F};
