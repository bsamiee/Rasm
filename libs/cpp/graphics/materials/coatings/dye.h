#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.3F) material_dye {
    packed_float3 color COLOR("Color the surface comes out in after a full bath, linear Rec.709");
    packed_float3 ground COLOR("Color of the undyed surface the recipe was matched on, which the bath makes up for. White where 0, as a bath stated on white cloth");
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
#include "graphics/shading/surfaces/sheets.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Absorption>
static inline auto redyed(const Surface_state held, const Absorption absorption) -> Surface_state {
    return held.with<&Surface_state::surface>(shading::repigmented(held.surface, [&](const Pigment own) {
        const Band_spectrum ratio = own.absorption.mapped(own.scattering, [](const float4 absorbed, const float4 turned) { return safe_div(absorbed, turned); });
        return Pigment{absorption(ratio) * own.scattering, own.scattering};
    }));
}

inline auto material_dye::operator()(const Surface_state held) const -> Surface_state {
    const float taken = depth * metal::mix(1.0F, 2.0F * held.pores.value, absorption) * uneven(held.stock.point, reach, brownian, mottling, held.stock.footprint(), seed);
    const Band_spectrum own = metal::any(float3(ground) > 0.0F) ? Pigment::from(float3(ground)).absorption : Band_spectrum();
    const Band_spectrum bath = Pigment::from(float3(color)).absorption.mapped(own, [&](const float4 wanted, const float4 had) { return metal::fdim(wanted, had) * taken; });
    return depth > 0.0F ? redyed(held, [&](const Band_spectrum before) { return before + bath; }) : held;
}

#endif
