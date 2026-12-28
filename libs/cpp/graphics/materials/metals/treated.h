#pragma once

#include "alloys.h"
#include "finishes.h"
#include "graphics/materials/coatings/films.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_heat {
    float temperature PARAMETER(parameter_unit_kelvin, 0.0F, 4000.0F, "Temperature where the heat reached, light showing from 800") USUAL(293.0F, 1600.0F);
    float ambient PARAMETER(parameter_unit_kelvin, 0.0F, 4000.0F, "Temperature it falls to far away");
    float origin PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Distance along that direction at which it starts to fall");
    float angle PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction it falls in");
    float reach PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Distance over which its excess falls by 2.72, 0 for a body heated through") USUAL(0.02F, 0.5F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the excess between places over the excess") USUAL(0.0F, 0.1F);
    float patch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between hot and cool places, 0 for an even heat") USUAL(0.01F, 0.2F);
    uint32_t seed MEANING("Draw of those places");
#ifdef __METAL_VERSION__
    auto operator()(const struct Surface_location at) const -> float;
#endif
} material_heat;

typedef struct ROLE(wear, 0.3F) material_glow {
    material_heat heat;
    float chill PARAMETER(parameter_unit_kelvin, 0.0F, 2000.0F, "How much cooler a crust of scale, slag or enamel stands than the metal under it") USUAL(0.0F, 250.0F);
#ifdef __METAL_VERSION__
    auto over(const Surface_state held, const metal_conductor& substrate) const -> Surface_state;
#endif
    STAGE
} material_glow;

typedef struct ROLE(finish, 0.2F) material_heat_tint {
    material_heat heat MEANING("Hottest each place stood");
    material_tarnish film MEANING("Oxide, with the thickness it reaches in the time and at the temperature below");
    float hold PARAMETER(parameter_unit_second, 0.0F, 10000000.0F, "Time the metal stood at that heat, 0 for none") USUAL(10.0F, 7200.0F);
    float period PARAMETER(parameter_unit_second, 1.0F, 10000000.0F, "Time in which the film reaches its thickness");
    float reference PARAMETER(parameter_unit_kelvin, 250.0F, 2000.0F, "Temperature at which it does");
    float order PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Power of the time the thickness follows, a half where a film slows its own growth and less where it seals the metal") USUAL(0.1F, 0.5F);
    float activation PARAMETER(parameter_unit_kelvin, 0.0F, 40000.0F, "Fall of the logarithm of the thickness per rise of the inverse temperature") USUAL(2000.0F, 12000.0F);
#ifdef __METAL_VERSION__
    auto over(const Surface_state held, const float relief, const metal_conductor& substrate = {}) const -> Surface_state;
#endif
    STAGE
} material_heat_tint;

typedef struct ROLE(substance, 0.2F) material_treated_metal {
    material_coating coating MEANING("What was grown, fired or sprayed on it: oxide with its dye, enamel, lacquer or mill scale");
    material_metal metal;
    material_heat_tint tint MEANING("Color that heat left on the bare metal");
    material_pass rework MEANING("Tool taken to it after that, through the coat to the metal where it goes deep enough");
    material_glow glow MEANING("Heat it still holds");
    STAGE
} material_treated_metal;

#ifdef __METAL_VERSION__

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/random/hash.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [HEAT]

inline auto material_heat::operator()(const Surface_location at) const -> float {
    const float beyond = metal::max(plane_axis(at, bearing(angle)).value - origin, 0.0F);
    const float place = patch > 0.0F ? unit_fields(at, patch, growth_hurst, seed)[0].value : 0.0F;
    return ambient + (temperature - ambient) * metal::exp(-safe_div(beyond, reach)) * metal::max(1.0F + unevenness * place, 0.0F);
}

inline auto material_glow::over(const Surface_state held, const metal_conductor& substrate) const -> Surface_state {
    constexpr float opaque = 100.0F;
    constexpr float dimmest = 500.0F;
    const float hot = heat(held.site) - chill * (1.0F - held.surface.conductor.a);
    const auto glowing = [&] {
        const bool exposed = held.surface.conductor.a > 0.0F && substrate.measured();
        const auto response = [&](const Wavelengths at) { return exposed ? substrate.absorptance(at) : float4(1.0F); };
        const Tristimulus radiant = observed(visible_light, metal_thermal_emitter{.temperature = hot, .optical_depth = opaque}, response);
        const auto treated = [&] {
            const float3 black = Tristimulus{.received = radiant.emitted}.light();
            const float3 oxide = black * (1.0F - metal::saturate(held.surface.base.rgb * held.surface.base.a));
            return metal::mix(oxide, metal::mix(black, radiant.light(), held.surface.conductor_weight), held.surface.conductor.a);
        };
        const float3 emitted = exposed ? treated() : radiant.light() * (1.0F - metal::saturate(surface_color(held.surface)));
        const float3 light = metal::max(emitted, 0.0F) + held.surface.emission.rgb * held.surface.emission.a;
        const float luminance = rec709_luma(light);
        return held.with<&Surface_state::surface>(with<&metal_surface_properties::emission>(held.surface, float4(safe_div(light, float3(luminance), float3(1.0F)), luminance)));
    };
    return hot > dimmest ? glowing() : held;
}

inline auto material_glow::operator()(const Surface_state held) const -> Surface_state { return over(held, {}); }

inline auto material_heat_tint::over(const Surface_state held, const float relief, const metal_conductor& substrate) const -> Surface_state {
    constexpr float thickest = 1.0e-5F;
    const auto grown = [&] {
        const float growth = order * metal::log(hold / period) + activation * (1.0F / reference - 1.0F / metal::max(heat(held.site), 1.0F));
        const material_tarnish oxide = with<&material_tarnish::thickness>(film, metal::min(film.thickness * metal::exp(growth), thickest));
        return oxide.over(held, relief, substrate);
    };
    return hold * film.thickness > 0.0F ? grown() : held;
}

inline auto material_heat_tint::operator()(const Surface_state held) const -> Surface_state { return over(held, held.height.value); }

// --- [TREATMENTS]

inline auto material_treated_metal::operator()(const Surface_state held) const -> Surface_state {
    const auto tinted = [&](const Surface_state made, const Surface_state from) { return tint.over(made, made.height.value - from.height.value, metal.alloy.metal); };
    const auto formed = [&](const Surface_state at) { return tinted(metal(at), at); };
    const Surface_state bare = metal(held);
    const Leveled_substrate under = leveled(held, coating.film.thickness > 0.0F ? coating.film.leveling : 0.0F, tinted(bare, held), formed);
    const Surface_state coated = coating.over(under.substrate, under.smoothed_height, under.substrate.wear);
    const auto reworked = [&] {
        const float oxide = under.substrate.surface.film_weight > 0.0F ? under.substrate.surface.film_thickness * 1.0e-6F : 0.0F;
        const float cover = metal::max(coated.coat.value - under.substrate.coat.value, 0.0F);
        return rework.through(coated, bare, cover + oxide, branch(metal.finish.seed, 32U));
    };
    return glow.over(rework.tool.share > 0.0F ? reworked() : coated, metal.alloy.metal);
}

#endif
