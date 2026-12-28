#pragma once

#include "alloys.h"
#include "graphics/materials/coatings/films.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(wear, 0.3F) material_glow {
    float temperature PARAMETER(parameter_unit_kelvin, 0.0F, 4000.0F, "Temperature where the heat reached, light showing from 800") USUAL(293.0F, 1600.0F);
    float ambient PARAMETER(parameter_unit_kelvin, 0.0F, 4000.0F, "Temperature it falls to far away");
    float origin PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Distance along that direction at which it starts to fall");
    float angle PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction it falls in");
    float reach PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Distance over which its excess falls by 2.72, 0 for a body heated through") USUAL(0.02F, 0.5F);
    float chill PARAMETER(parameter_unit_kelvin, 0.0F, 2000.0F, "How much cooler a crust of scale, slag or enamel stands than the metal under it") USUAL(0.0F, 250.0F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the excess between places over the excess") USUAL(0.0F, 0.1F);
    float patch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between hot and cool places, 0 for an even heat") USUAL(0.01F, 0.2F);
    uint32_t seed MEANING("Draw of those places");
#ifdef __METAL_VERSION__
    auto over(const Surface_state held, const metal_conductor& substrate) const -> Surface_state;
#endif
    STAGE
} material_glow;

typedef struct ROLE(substance, 0.2F) material_treated_metal {
    material_coating coating MEANING("What was grown, fired or sprayed on it: oxide with its dye, enamel, lacquer or mill scale");
    material_metal metal;
    material_strands scores MEANING("Scratches deep enough to cut through that to the metal");
    material_glow glow MEANING("Heat it still holds");
    STAGE
} material_treated_metal;

#ifdef __METAL_VERSION__

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/gradient_noise.h"
#include "graphics/shading/color/spectra.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_glow::over(const Surface_state held, const metal_conductor& substrate) const -> Surface_state {
    constexpr float opaque = 100.0F;
    constexpr float dimmest = 500.0F;
    const float beyond = metal::max(plane_axis(held.site, bearing(angle)).value - origin, 0.0F);
    const float place = patch > 0.0F ? unit_fields(held.site, patch, growth_hurst, seed)[0].value : 0.0F;
    const float excess = (temperature - ambient) * metal::exp(-safe_div(beyond, reach)) * metal::max(1.0F + unevenness * place, 0.0F);
    const float hot = ambient + excess - chill * (1.0F - held.surface.conductor.a);
    const auto glowing = [&] {
        const bool exposed = held.surface.conductor.a > 0.0F && substrate.measured();
        const auto response = [&](const Wavelengths at) { return exposed ? substrate.absorptance(at) : float4(1.0F); };
        const Tristimulus heat = observed(visible_light, metal_thermal_emitter{.temperature = hot, .optical_depth = opaque}, response);
        const auto treated = [&] {
            const float3 black = Tristimulus{.received = heat.emitted}.light();
            const float3 oxide = black * (1.0F - metal::saturate(held.surface.base.rgb * held.surface.base.a));
            return metal::mix(oxide, metal::mix(black, heat.light(), held.surface.conductor_weight), held.surface.conductor.a);
        };
        const float3 emitted = exposed ? treated() : heat.light() * (1.0F - metal::saturate(surface_color(held.surface)));
        const float3 light = metal::max(emitted, 0.0F) + held.surface.emission.rgb * held.surface.emission.a;
        const float luminance = rec709_luma(light);
        return held.with<&Surface_state::surface>(with<&metal_surface_properties::emission>(held.surface, float4(safe_div(light, float3(luminance), float3(1.0F)), luminance)));
    };
    return hot > dimmest ? glowing() : held;
}

inline auto material_glow::operator()(const Surface_state held) const -> Surface_state { return over(held, {}); }

inline auto material_treated_metal::operator()(const Surface_state held) const -> Surface_state {
    const Leveled_substrate under = leveled(held, coating.film.thickness > 0.0F ? coating.film.leveling : 0.0F, held >> metal, metal);
    const Surface_state coated = coating.over(under.substrate, under.smoothed_height, under.substrate.wear);
    const auto scored = [&] {
        const Strand_contact cut = scores.drawn<material_strand_candidates, Strand_contact>(straight_guide(coated.stock, 0.0F));
        return coated.replaced(under.substrate.surface, cut.coverage(), held.constituent).raised(cut.height);
    };
    return glow.over(scores.density > 0.0F ? scored() : coated, metal.alloy.metal);
}

#endif
