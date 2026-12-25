#pragma once

#include "../layouts/units.h"
#include "sheet.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_glazing {
    material_units units;
    material_glass glass;
    material_constituent joint MEANING("Mortar or sealant between units");
    packed_float2 rim PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Breadth of the fused seam or flange along each edge, and the glass light crosses there");
    STAGE
} material_glazing;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_glazing::operator()(const Surface_state held) const -> Surface_state {
    const Laid_unit unit = units.laid(held);
    const auto pane = [&] {
        const Surface_state piece = unit.state.with<&Surface_state::site>(unit.state.stock) >> glass;
        auto surface = piece.surface;
        surface.thickness += rim.x > 0.0F ? coverage(-unit.state.edge - rim.x, 0.25F * rim.x).value * rim.y : 0.0F;
        return piece.with<&Surface_state::surface, &Surface_state::site>(surface, held.site);
    };
    return unit.filled(pane(), unit.bed.with<&Surface_state::surface, &Surface_state::constituent>(surfaced(joint), uint(material_glass_constituents)));
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_glazing material_glazing_glass_block = {
    .units = {.cell = material_cell_stack, .module = {0.2F, 0.2F}, .tolerance = {.shift = {8.0e-4F, 8.0e-4F}, .tilt = {0.002F, 0.002F}, .reach = 0.1F, .span = 1.0F}, .edge = {.width = 0.012F, .depth = 0.004F, .fullness = 2.0F, .corner = 0.006F}, .joint = {.width = {0.01F, 0.01F}, .recess = 0.003F, .hollow = 0.002F, .fullness = 2.0F}, .turns = 4U},
    .glass = {.sheet = {.matrix = material_medium_clear_glass, .faces = {material_face_floated, {.swell = {0.0016F, 0.045F}}}, .thickness = 0.016F}},
    .joint = {.color = {0.62F, 0.61F, 0.58F, 1.0F}, .roughness = 0.85F, .ior = 1.5F},
    .rim = {0.011F, 0.064F}
};

PRESET material_glazing material_glazing_channel = {
    .units = {.cell = material_cell_stack, .module = {0.265F, 3.0F}, .tolerance = {.reach = 0.1F, .span = 1.0F}, .edge = {.width = 0.007F, .depth = 0.004F, .fullness = 2.0F}, .joint = {.width = {0.003F, 0.0F}, .recess = 0.004F, .fullness = 2.0F}, .turns = 1U},
    .glass = {.sheet = {.matrix = material_medium_clear_glass, .faces = {material_face_floated, {.figures = {{.pitch = {0.004F, 0.004F}, .depth = 1.5e-4F, .rounding = 0.5F, .scatter = 0.9F, .spread = 0.6F}}}}, .thickness = 0.007F}},
    .joint = {.color = {0.5F, 0.5F, 0.49F, 1.0F}, .roughness = 0.4F, .ior = 1.41F},
    .rim = {0.007F, 0.053F}
};
