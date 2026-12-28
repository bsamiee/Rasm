#pragma once

#include "graphics/materials/layouts/joints.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/parameter.h"
#include "sheet.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/solids.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 1.0F) material_glazing {
    material_units units;
    material_glass glass;
    material_joint joint;
    material_constituent filler MEANING("Mortar or sealant between units");
    float back_wall PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Thickness of the second glass wall across a hollow unit's cavity");
    float rim PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Breadth of the seam or flange along each edge, 0 for none");
    float rim_depth PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Further glass light crosses there");
    STAGE
} material_glazing;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_glazing::operator()(const Surface_state held) const -> Surface_state {
    const Laid_unit laid = units.laid(held);
    const Surface_state unit = laid.state;
    const float flange = rim > 0.0F ? unit_coverage(-unit.edge - rim, 0.5F * rim).value * rim_depth : 0.0F;
    const auto sheet = with<&material_solid::thickness>(glass.sheet, glass.sheet.thickness + back_wall + flange);
    const auto pane = with<&material_glass::sheet, &material_glass::pane>(glass, sheet, back_wall > 0.0F ? 1U : glass.pane);
    const Surface_state piece = unit.with<&Surface_state::site>(unit.stock) >> pane;
    const Surface_state sealed = joint.bedded(unit).with<&Surface_state::surface, &Surface_state::constituent>(filler.surface(), uint(material_glass_constituent_filler)).raised(filler.relief);
    return laid.clipped(pointed(piece.with<&Surface_state::site>(held.site), sealed));
}

#endif
