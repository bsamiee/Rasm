#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/detachment.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(join, 0.3F) SUBJECT(joints) material_mounting {
    material_guide outline PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Distance from the edge of the sheet, below 0 inside. It covers the whole face where it follows no field");
    material_blisters blisters MEANING("Places the paste or the thread missed or let go, where the sheet stands off");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Area the sheet covers");
    float following PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the relief behind that shows in the sheet where it is held down");
    float returning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light sent back from behind that reaches the sheet, 1 where it is held down and less where it hangs free");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height of the sheet over what it lies on, 0 for the thickness it was made with") USUAL(0.0F, 0.002F);
    float roll PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Width of the edge turned under, 0 for a cut one") USUAL(0.0F, 0.006F);
    float raggedness PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Standard deviation of a cut edge from its line") USUAL(0.0F, 0.0005F);
    uint32_t seed SEED("Draw of the blisters and the edge");
    JOIN
} material_mounting;

#ifdef __METAL_VERSION__

#include "graphics/materials/composition.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/surfaces/sheets.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_mounting::operator()(const Surface_state held, const Surface_state second, const Dual<2> area) const -> Surface_state {
    const Layer_loss loose = blisters.share * blisters.radius > 0.0F ? blisters(second.stock, seed) : Layer_loss{};
    const Dual<2> stuck = max(1.0F - loose.lift * safe_div(1.0F, blisters.rise), 0.0F);
    const float laid = thickness > 0.0F ? thickness : second.surface.thickness;
    const auto cut = [&] {
        const Dual<2> line = -outline(held.site);
        return raggedness > 0.0F ? line + rough(held.site, 2.0F * raggedness, brownian, branch(seed, 1U)) * raggedness : line;
    };
    const bool shaped = outline.field != 0U;
    const Dual<2> inside = shaped ? cut() : Dual<2>(INFINITY);
    const auto turned = [&] {
        const Dual<2> lip = saturate(inside / laid);
        return laid * (sqrt(max(lip * (2.0F - lip), 0x1p-12F)) - smoothstep(roll, roll + 2.0F * laid, inside));
    };
    const Dual<2> rim = shaped && roll * laid > 0.0F ? turned() : Dual<2>();
    const shading::Sheet behind = shading::sheet_light(held.surface);
    const auto mounted = with<&metal_surface_properties::thin_wall, &metal_surface_properties::thickness, &metal_surface_properties::opacity>(
        shading::lit_through(second.surface, laid_over(shading::sheet_light(second.surface), shading::Sheet{behind.reflected * returning, behind.transmitted})),
        held.surface.thin_wall,
        held.surface.thickness > 0.0F ? held.surface.thickness + second.surface.thickness : 0.0F,
        1.0F);
    const Surface_state raised = second.raised(held.coat * stuck * following + loose.lift + laid + rim);
    const Dual<2> cover = area * (1.0F - loose.share) * (shaped ? shape_coverage(-inside) : Dual<2>(1.0F)) * second.surface.opacity;
    return covered(held, raised.with<&Surface_state::surface>(mounted), cover, following);
}

#endif
