#pragma once

#include "../../shading/parameter.h"
#include "../layouts/joints.h"
#include "../layouts/units.h"
#include "../stage.h"
#include "../structure/fractures.h"
#include "sheet.h"

#ifdef __METAL_VERSION__
#include "../structure/solids.h"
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
    const Surface_state unit = units(held);
    const Surface_state piece = unit.with<&Surface_state::site>(unit.stock) >> glass;
    const float flange = rim > 0.0F ? coverage(-unit.edge - rim, 0.5F * rim).value * rim_depth : 0.0F;
    const auto body = with<&metal_surface_properties::thickness>(piece.surface, piece.surface.thickness + back_wall + flange);
    const auto surface = back_wall > 0.0F ? with<&metal_surface_properties::thin_wall>(body, 1.0F) : body;
    const Surface_state sealed = joint.bedded(unit).with<&Surface_state::surface, &Surface_state::constituent>(surfaced(filler), uint(material_glass_constituents));
    return pointed(piece.with<&Surface_state::surface, &Surface_state::site>(surface, held.site), sealed);
}

#endif
