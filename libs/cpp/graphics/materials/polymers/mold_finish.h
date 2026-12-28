#pragma once

#include "graphics/materials/metals/sheet.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/gaussian_field.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.02F) material_etching {
    float pitch PARAMETER(parameter_unit_meter, 0.00001F, 0.1F, "Distance between islands of the resist") USUAL(0.0002F, 0.003F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Departure of an outline each halving of that distance keeps") USUAL(0.2F, 0.6F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the mold the acid reached, 0 for none");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Depth of the bite, which stands up on the part") USUAL(0.00001F, 0.0002F);
    float undercut PARAMETER(parameter_unit_one, 0.01F, 4.0F, "Width of a wall over its depth");
    uint32_t seed MEANING("Draw of the resist");
    STAGE
} material_etching;

typedef struct ROLE(finish, 0.1F) material_bosses {
    material_stamping shapes MEANING("Studs, dimples or bubbles the mold holds, their section falling below 0 for a pit");
    float failing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of them that wore or collapsed");
    float slump PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Most of its height one of those lost at its crown, 0 for none");
    float crumple PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between places of one that gave way more, 0 where each sank whole") USUAL(0.001F, 0.02F);
    STAGE
} material_bosses;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ETCHING]

[[gnu::always_inline]] inline auto material_etching::operator()(const Surface_state held) const -> Surface_state {
    const auto bitten = [&] {
        const Dual<2> resist = ruggedness(held.stock, float3(pitch), raggedness, seed);
        return held.raised(patches(resist, share, metal::length(resist.slope) * safe_div(undercut * depth, held.stock.footprint())) * depth);
    };
    return share * depth * undercut * pitch > 0.0F ? bitten() : held;
}

// --- [ENGRAVED_SHAPES]

[[gnu::always_inline]] inline auto material_bosses::operator()(const Surface_state held) const -> Surface_state {
    const Surface_state pressed = shapes(held);
    const float2 draw = unit_draws(pressed.element, 1U).xy;
    const auto sunken = [&] {
        const Dual<2> rise = pressed.height - held.height;
        const Dual<2> given = crumple > 0.0F ? shape_coverage(-undulation(held.stock, float3(crumple), pressed.element), farthest_deviation) : Dual<2>(draw.y);
        return pressed.raised(rise * abs(rise) * given * (-slump / shapes.gauge));
    };
    return shapes.gauge * slump > 0.0F && draw.x < failing ? sunken() : pressed;
}

#endif
