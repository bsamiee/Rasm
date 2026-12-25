#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../layouts/joints.h"
#include "../layouts/units.h"
#include "../stage.h"
#include "../structure/fractures.h"
#include "../structure/solids.h"
#include "sheet.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 1.0F) material_glazing {
    material_units units;
    material_glass glass;
    material_joint joint;
    material_constituent filler MEANING("Mortar or sealant between units");
    float rim PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Breadth of the seam or flange along each edge, 0 for none");
    float rim_depth PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Further glass light crosses there");
    STAGE
} material_glazing;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_glazing::operator()(const Surface_state held) const -> Surface_state {
    const Surface_state unit = units(held);
    const Surface_state piece = unit.with<&Surface_state::site>(unit.stock) >> glass;
    const float thickened = coverage(-unit.edge - rim, rim).value * rim_depth * float(rim > 0.0F);
    const auto surface = with<&metal_surface_properties::thickness>(piece.surface, piece.surface.thickness + thickened);
    const Surface_state sealed = joint.bedded(unit).with<&Surface_state::surface, &Surface_state::constituent>(surfaced(filler), uint(material_glass_constituents));
    return pointed(piece.with<&Surface_state::surface, &Surface_state::site>(surface, held.site), sealed);
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_glazing material_glazing_glass_block = {
    .units = {.size = {0.19F, 0.19F}, .joint = {0.01F, 0.01F}, .depth = 0.02F, .cell = material_cell_stack, .tolerance = {.shift = {8.0e-4F, 8.0e-4F}, .tilt = {0.002F, 0.002F}, .reach = 0.1F, .span = 1.0F}, .edge = {.width = 0.012F, .depth = 0.004F, .fullness = 2.0F, .corner = 0.006F}, .turns = 4U},
    .glass = {.sheet = {.matrix = material_medium_clear_glass, .faces = {material_face_floated, {.swell = {.height = 0.0016F, .width = 0.045F}}}, .thickness = 0.008F}},
    .joint = {.recess = 0.003F, .hollow = 0.002F, .fullness = 2.0F, .feather = 2.0F},
    .filler = {.color = {0.62F, 0.61F, 0.58F}, .roughness = 0.85F, .ior = 1.5F},
    .rim = 0.011F,
    .rim_depth = 0.032F
};

PRESET material_glazing material_glazing_channel = {
    .units = {.size = {0.262F, 3.0F}, .joint = {0.003F, 0.0F}, .depth = 0.02F, .cell = material_cell_stack, .tolerance = {.reach = 0.1F, .span = 1.0F}, .edge = {.width = 0.007F, .depth = 0.004F, .fullness = 2.0F}, .turns = 1U},
    .glass = {.sheet = {.matrix = material_medium_clear_glass, .faces = {material_face_floated, {.figures = {{.pitch = {0.004F, 0.004F}, .depth = 1.5e-4F, .rounding = 0.5F, .scatter = 0.9F, .spread = 0.6F}}}}, .thickness = 0.007F}},
    .joint = {.recess = 0.004F, .fullness = 2.0F, .feather = 2.0F},
    .filler = {.color = {0.5F, 0.5F, 0.49F}, .roughness = 0.4F, .ior = 1.41F},
    .rim = 0.007F,
    .rim_depth = 0.053F
};
