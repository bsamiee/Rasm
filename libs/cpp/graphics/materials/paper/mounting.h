#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(join, 0.3F) material_mounting {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Area the sheet covers");
    float contact PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light that returns through the sheet from what lies behind it, 1 where it is pasted down, less where it hangs free");
    float following PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the relief behind that shows in the sheet");
    uint32_t reserved;
    JOIN
} material_mounting;

static_assert(sizeof(material_mounting) == 16U);

#ifdef __METAL_VERSION__

#include "graphics/materials/composition.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/surfaces/diffuse.h"
#include "graphics/shading/surfaces/properties.h"
#include "optics.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_mounting::operator()(const Surface_state held, const Surface_state second, const Dual<2> area) const -> Surface_state {
    const shading::Sheet light = laid_over(sheet_light(second.surface), sheet_light(held.surface) * contact);
    const auto mounted = with<&metal_surface_properties::thin_wall, &metal_surface_properties::opacity>(lit_through(second.surface, light), held.surface.thin_wall, 1.0F);
    const Surface_state laid = second.raised(held.coat * following + second.surface.thickness);
    return covered(held, laid.with<&Surface_state::surface>(mounted), area * second.surface.opacity, following);
}

#endif
