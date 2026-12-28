#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.2F) material_fluorescence {
    packed_float3 color TINT("Light given off over white light of the same energy, linear Rec.709");
    float yield PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Photons given off over photons absorbed") USUAL(0.05F, 0.6F);
    float emission PARAMETER(parameter_unit_micrometer, 0.3F, 1.0F, "Mean wavelength of the light given off") USUAL(0.42F, 0.65F);
    packed_float2 band PARAMETER(parameter_unit_micrometer, 0.0F, 1.0F, "Center of the band that excites it, and its width at half height") USUAL(0.03F, 0.45F);
    float absorption PARAMETER(parameter_unit_per_meter, 0.0F, 1000000.0F, "Light the ions absorb at the center of that band, 0 for a glass that never glows") USUAL(1.0F, 2000.0F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance inside the edge of a piece over which trapped light leaves it") USUAL(0.001F, 0.01F);
    STAGE
} material_fluorescence;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_fluorescence::operator()(const Surface_state held) const -> Surface_state {
    const auto glowing = [&] {
        const auto& surface = held.surface;
        const float index = metal::max(surface.ior, 1.0F);
        const float cone = 1.0F - metal::sqrt(metal::max(1.0F - 1.0F / (index * index), 0.0F));
        const float lost = 1.0F - material_constituent::of(surface).transmitted(surface.thickness).a;
        const float facing = 0.5F * metal::mix(cone, 1.0F, lost);
        const float2 half_extent = float3(held.unit.half_extent).xy;
        const float gathered = metal::all(metal::isfinite(half_extent)) && reach > 0.0F ? half_extent.x * half_extent.y / ((half_extent.x + half_extent.y) * reach) : 0.0F;
        const float edging = (1.0F - 2.0F * facing) * gathered * metal::exp(safe_div(metal::min(held.edge.value, 0.0F), reach, -INFINITY));
        const float strongest = metal::max3(color.x, color.y, color.z);
        const float returned = yield * band.x / emission * -expm1(-absorption * surface.thickness) * (facing + edging) * strongest;
        return with<&metal_surface_properties::fluorescence, &metal_surface_properties::fluorescence_band>(surface, float4(float3(color) / strongest, metal::saturate(returned)), float2(band));
    };
    return absorption * yield > 0.0F ? held.with<&Surface_state::surface>(glowing()) : held;
}

#endif
