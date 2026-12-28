#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/solids.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.05F) material_pearl {
    float weight PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face that keeps its tablets in order, 0 for a body without them");
    float patches PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of that share from place to place");
    float tablet PARAMETER(parameter_unit_micrometer, 0.05F, 2.0F, "Mean thickness of a tablet") USUAL(0.25F, 0.6F);
    float disorder PARAMETER(parameter_unit_micrometer, 0.0F, 1.0F, "Deviation of thickness from one tablet to the next below it, more giving paler colors") USUAL(0.01F, 0.05F);
    float spread PARAMETER(parameter_unit_micrometer, 0.0F, 1.0F, "Deviation of the mean from place to place") USUAL(0.01F, 0.1F);
    float reach PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance between places of one color");
    float hurst PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Ragged places at 0, soft ones at 1");
    float terrace PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between the growth lines a cut through the tablets shows, 0 for none");
    float step PARAMETER(parameter_unit_micrometer, 0.0F, 1.0F, "Change of thickness across one growth line");
    float ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Index of refraction of a tablet") USUAL(1.53F, 1.686F);
    float tablets PARAMETER(parameter_unit_one, 1.0F, 1000.0F, "Tablets light crosses before the body scatters it, more giving a stronger luster") USUAL(20.0F, 300.0F);
    float organic PARAMETER(parameter_unit_micrometer, 0.0F, 0.1F, "Thickness of the sheet of protein between tablets") USUAL(0.01F, 0.03F);
    float organic_ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Index of refraction of that sheet") USUAL(1.4F, 1.73F);
    float mosaic PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness a stack of tilted tablets reflects with") USUAL(0.1F, 0.35F);
    uint32_t seed MEANING("Draw of the shell");
    STAGE
} material_pearl;

typedef struct ROLE(substance, 0.1F) material_translucent {
    material_solid body;
    material_pearl pearl;
    STAGE
} material_translucent;

#ifdef __METAL_VERSION__

#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/gradient_noise.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/properties.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_pearl::operator()(const Surface_state held) const -> Surface_state {
    const auto grown = [&] {
        const float pixel = held.stock.footprint();
        const Wander flowed = wander(held.stock.point, reach, hurst, 1.0F, pixel, branch(seed, 1U));
        const float4 standard = flowed.standard();
        const float width = safe_div(reach * metal::length(float2(flowed.rate[0].y, flowed.rate[1].y)) * pixel, terrace);
        const float level = safe_div(flowed.shift.y * reach, terrace) + 0.5F * width;
        const float line = metal::floor(level);
        const float stepped = terrace > 0.0F ? step : 0.0F;
        const float seen = noise_visibility(width);
        const auto terraced = [&](const float index) { return unit_draws(int2(int(index), 0), branch(seed, 2U)).x - 0.5F; };
        const float change = metal::mix(terraced(line - 1.0F), terraced(line), metal::saturate(safe_div(level - line, width, 1.0F)));
        const float hidden = metal::length(float2((1.0F - noise_visibility(pixel / reach)) * spread, (1.0F - seen) * stepped * metal::rsqrt(12.0F)));
        const Repeated_layers stack{{ior, metal::max(tablet + spread * standard.x + seen * stepped * change, 0.0F)}, {organic_ior, organic}, disorder, hidden, tablets};
        const auto returned = [&](const float cosine) { return metal::saturate(observed(visible_light, illuminant_d65, [&](const Wavelengths at) { return stack(cosine, at); }).reflectance()); };
        const float3 facing = returned(1.0F);
        const float3 tilted = returned(conductor_edge_cosine);
        const float strongest = metal::max3(facing.x, facing.y, facing.z);
        const auto lustrous = with<&metal_surface_properties::conductor, &metal_surface_properties::edge, &metal_surface_properties::roughness>(
            held.surface, float4(safe_div(facing, float3(strongest)), 1.0F), safe_div(tilted, float3(metal::max3(tilted.x, tilted.y, tilted.z))), metal::max(held.surface.roughness, mosaic));
        return held.with<&Surface_state::surface>(phase_mixed(held.surface, lustrous, weight * metal::saturate(1.0F + patches * standard.z) * strongest));
    };
    return weight > 0.0F ? grown() : held;
}

inline auto material_translucent::operator()(const Surface_state held) const -> Surface_state {
    return Formed<material_translucent, &material_translucent::body, &material_translucent::pearl>{*this}(held);
}

#endif
