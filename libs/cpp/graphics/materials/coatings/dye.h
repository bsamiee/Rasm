#pragma once

#ifndef __METAL_VERSION__
#include <stdint.h>
#endif

#include "data/parameters/vectors.h"
#include "graphics/materials/stage.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.3F) SUBJECT(color) material_dye {
    packed_float3 color COLOR("Color the surface comes out in after a full bath, linear Rec.709");
    packed_float3 ground COLOR("Color of the undyed surface the recipe was matched on, which the bath makes up for. White where 0, as a bath stated on white cloth");
    float depth PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Dye taken up against a full bath") USUAL(0.1F, 2.0F);
    float penetration PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth over which the bath thins to 1/e, a face worn past it keeping the color it had, 0 for matter dyed right through")
        USUAL(0.0F, 0.0005F);
    float absorption PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far uptake follows open pores, level at 0 and in proportion to them at 1") USUAL(0.0F, 0.8F);
    float flexing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of it bending drives out of creases the body opened, which pales them, as milling does to leather") USUAL(0.0F, 0.8F);
    float retention PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Log contrast of dye retained in recesses as the ridges are wiped");
    float mottling PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of uptake over the surface") USUAL(0.0F, 0.3F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between places of strong and weak uptake") USUAL(0.02F, 0.5F);
    float rim PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Further uptake at an edge, where a bath creeps in or sour air and soot brown a page first") USUAL(0.0F, 3.0F);
    float rim_reach PARAMETER(parameter_unit_meter, 0.0001F, 0.5F, "Distance from the edge over which that falls to 37%") USUAL(0.003F, 0.04F);
    uint32_t seed SEED("Draw of the bath");
    STAGE
} material_dye;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_dye::operator()(const Surface_state held) const -> Surface_state {
    constexpr float ragged = 0.35F;
    const auto crept = [&] {
        const float frayed = metal::exp(ragged * rough(held.stock, 8.0F * rim_reach, brownian, branch(seed, 1U)).value);
        return rim * bordering(held, -min(held.edge, 0.0F), rim_reach / frayed).value;
    };
    const float reached = (1.0F - flexing * held.wear) * (penetration > 0.0F ? metal::exp(-metal::max(held.surroundings.worn.value, 0.0F) / penetration) : 1.0F);
    const float recess = metal::saturate(held.pores.value) * safe_div(held.pore_depth.value, metal::max(penetration, held.pore_depth.value));
    const float deposited = 1.0F / surface_tone(held, reach, -recess, retention);
    const float taken = reached * deposited * (depth + (rim > 0.0F ? crept() : 0.0F)) * metal::mix(1.0F, 2.0F * held.pores.value, absorption) * uneven(held.stock, reach, mottling, seed).value;
    const Band_spectrum own = metal::any(float3(ground) > 0.0F) ? Pigment::from(float3(ground)).absorption : Band_spectrum();
    const Band_spectrum bath = Pigment::from(float3(color)).absorption.mapped(own, [&](const float4 wanted, const float4 had) { return metal::fdim(wanted, had) * taken; });
    return taken > 0.0F ? redyed(held, [&](const Band_spectrum before) { return before + bath; }) : held;
}

#endif
