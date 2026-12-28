#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/detachment.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(join, 0.3F) material_mounting {
    material_blisters blisters MEANING("Places the paste missed or let go, where the sheet stands off");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Area the sheet covers");
    float following PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the relief behind that shows in the sheet where it is stuck");
    float returning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light sent back from behind that reaches the sheet, 1 where it is pasted down and less where it hangs free");
    uint32_t seed MEANING("Draw of the blisters");
    JOIN
} material_mounting;

#ifdef __METAL_VERSION__

#include "graphics/materials/composition.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/surfaces/sheets.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_mounting::operator()(const Surface_state held, const Surface_state second, const Dual<2> area) const -> Surface_state {
    const Layer_loss loose = blisters.share * blisters.radius > 0.0F ? blisters(second.stock, second.stock.curvature, seed) : Layer_loss{};
    const Dual<2> stuck = max(1.0F - loose.lift * safe_div(1.0F, blisters.rise), 0.0F);
    const shading::Sheet behind = shading::sheet_light(held.surface);
    const auto mounted = with<&metal_surface_properties::thin_wall, &metal_surface_properties::thickness, &metal_surface_properties::opacity>(
        shading::lit_through(second.surface, laid_over(shading::sheet_light(second.surface), shading::Sheet{behind.reflected * returning, behind.transmitted})),
        held.surface.thin_wall,
        held.surface.thickness > 0.0F ? held.surface.thickness + second.surface.thickness : 0.0F,
        1.0F);
    const Surface_state laid = second.raised(held.coat * stuck * following + loose.lift + second.surface.thickness);
    return covered(held, laid.with<&Surface_state::surface>(mounted), area * (1.0F - loose.share) * second.surface.opacity, following);
}

#endif
