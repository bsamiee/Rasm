#pragma once

#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(wear, 0.05F) SUBJECT(age) material_pilling {
    material_marks pills MEANING("Lumps rubbed fibers wound themselves into, their depth below 0, crowded where the cloth is rubbed most");
    float fiber PARAMETER(parameter_unit_meter, 0.000001F, 0.001F, "Diameter of the fibers wound into it");
    float pale PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the dye a pill lost");
    STAGE
} material_pilling;

#ifdef __METAL_VERSION__

#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_pilling::operator()(const Surface_state held) const -> Surface_state {
    constexpr float strands = 3.0F;
    constexpr float relief = 0.3F;
    const auto rolled = [&] {
        const Surface_location at = held.stock;
        const Impression lumps = pills.landed(at);
        const Dual<2> wound = undulation(at, float3(strands * fiber), branch(pills.seed, 72U)) * relief;
        const float left = metal::mix(1.0F, (1.0F - pale) * metal::exp(-wound.value), lumps.pressed.value);
        return redyed(held, [&](const Band_spectrum own) { return own * left; }).raised(lumps.rise * (1.0F + wound * metal::abs(pills.depth)));
    };
    return pills.active() ? rolled() : held;
}

#endif
