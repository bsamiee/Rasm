#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.3F) material_dye {
    packed_float3 color COLOR("Color a white surface takes in a full bath, linear Rec.709");
    float depth PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Dye taken up against a full bath") USUAL(0.1F, 2.0F);
    float absorption PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far uptake follows open pores, level at 0 and in proportion to them at 1") USUAL(0.0F, 0.8F);
    float mottling PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of uptake over the surface") USUAL(0.0F, 0.3F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between places of strong and weak uptake") USUAL(0.02F, 0.5F);
    uint32_t seed MEANING("Draw of the bath");
    STAGE
} material_dye;

#ifdef __METAL_VERSION__

#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/surfaces/properties.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Absorption>
static inline auto redyed(const Surface_state held, const Absorption absorption) -> Surface_state {
    const auto toned = [&](const float4 color) { return float4(Pigment{absorption(Pigment::from(color.rgb).absorption), 1.0F}.opaque().color(), color.a); };
    return held.with<&Surface_state::surface>(with<&metal_surface_properties::base, &metal_surface_properties::subsurface, &metal_surface_properties::fuzz>(
        held.surface, toned(held.surface.base), toned(held.surface.subsurface), toned(held.surface.fuzz)));
}

inline auto material_dye::operator()(const Surface_state held) const -> Surface_state {
    const float taken = depth * metal::mix(1.0F, 2.0F * held.pores.value, absorption) * uneven(held.stock.point, reach, brownian, mottling, held.stock.footprint(), seed);
    const Band_spectrum bath = Pigment::from(float3(color)).absorption * taken;
    return depth > 0.0F ? redyed(held, [&](const Band_spectrum own) { return own + bath; }) : held;
}

#endif
