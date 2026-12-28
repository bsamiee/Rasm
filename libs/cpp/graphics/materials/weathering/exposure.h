#pragma once

#include "graphics/imaging/relief/erosion.h"
#include "graphics/imaging/relief/sky_view.h"
#include "graphics/materials/stage.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(wear, 0.3F) SUBJECT(age) material_weathering {
    imaging_relief_sky_view sky MEANING("Horizon of the surface at this point in its history");
    imaging_relief_erosion weather MEANING("Storms of this exposure and how the ground answers them. No storms leave the surface intact");
    float finest PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Smallest edge or crevice that wears by itself, then three of 4 times the last. 0 keeps those measured before") USUAL(0.0002F, 0.01F);
    float burnish PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Erosion depth that polishes a surface by half. Zero leaves its finish intact");
    float reach PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Way its water carries what earlier stages deposited until 1/e is left, for a leak to lay down. 0 for none") USUAL(0.01F, 0.5F);
    WEAR
} material_weathering;

typedef struct ROLE(wear, 3.0F) SUBJECT(age) material_eaves {
    float overhang PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "How far a roof, a sill or a brow stands out over the drawn face below it. An object has its own") USUAL(0.02F, 1.5F);
    float height PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Height of its edge over the origin of the material");
    float slant PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Meters the rain comes down that face for each meter it comes closer, as the slant of a storm") USUAL(1.0F, 5.0F);
    STAGE
} material_eaves;

static_assert(sizeof(material_eaves) == 12U);

#ifdef __METAL_VERSION__

#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/surfaces/properties.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_weathering::lost(const Surface_state held) const -> Surface_loss { return max(held.surroundings.worn, 0.0F); }

[[gnu::always_inline]] inline auto material_weathering::operator()(const Surface_state held, const Dual<2> taken) const -> Surface_state {
    constexpr float opaque = 1.0e-4F;
    constexpr float loose_roughness = 0.95F;
    constexpr float loose_pores = 0.4F;
    const float polish = burnish > 0.0F ? taken.value / (taken.value + burnish) : 0.0F;
    const auto face = with<&shading_surface_properties::roughness, &shading_surface_properties::coat_roughness>(
        held.surface, held.surface.roughness * (1.0F - polish), held.surface.coat_roughness * (1.0F - polish));
    const auto standing = [&] {
        const float kept = 1.0F - weather.ground.yielding(held.hardness.value) / weather.ground.yielding(held.body_hardness);
        const Dual<2> proud = min(max(taken * kept, -0.5F * held.constituent_breadth), 0.5F * held.constituent_breadth);
        const Dual<2> rim = max(-held.constituent_edge, 0.0F);
        const float rise = 2.0F * safe_div(proud.value, held.constituent_breadth);
        return held.constituent_breadth > held.site.footprint() ? min(max(proud, -rim), rim) : held.site.unresolved_slopes(rise * rise);
    };
    const bool grained = held.body_hardness > 0.0F && metal::isfinite(held.constituent_breadth);
    const Surface_state worn = held.with<&Surface_state::surface, &Surface_state::wear>(face, metal::max(held.wear, polish)).raised(grained ? standing() : Dual<2>());
    const Dual<2> lying = max(held.surroundings.loose - held.surroundings.worn, 0.0F);
    const auto laid = [&]() __attribute__((always_inline)) {
        return worn.with<&Surface_state::surroundings>(with<&Surface_surroundings::loose>(held.surroundings, Dual<2>()))
            .strewn(lying, dielectric_surface(held.surroundings.matter, loose_roughness), 1.0F - exp(lying * (-1.0F / opaque)), loose_pores);
    };
    return weather.storm.storms > 0.0F ? laid() : worn;
}

[[gnu::always_inline]] inline auto material_eaves::operator()(const Surface_state held) const -> Surface_state {
    const auto& around = held.surroundings;
    const float3 gravity = surface_axes(held.site) * (around.facing * float3(1.0F, 1.0F, -1.0F));
    const float beneath = height + metal::dot(held.site.point, gravity);
    const auto sheltered = [&]() __attribute__((always_inline)) {
        const float reached = metal::exp(-overhang * slant / beneath);
        return held.with<&Surface_state::surroundings, &Surface_state::local_visibility>(
            with<&Surface_surroundings::rain>(around, around.rain * reached), held.local_visibility * beneath * metal::rsqrt(beneath * beneath + overhang * overhang));
    };
    return metal::min(beneath, overhang) > 0.0F ? sheltered() : held;
}

#endif
