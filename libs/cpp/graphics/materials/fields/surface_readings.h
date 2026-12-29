#pragma once

#include "graphics/materials/cement/formwork.h"     // IWYU pragma: export
#include "graphics/materials/structure/roughness.h" // IWYU pragma: export
#include "graphics/materials/tooling/lanes.h"       // IWYU pragma: export

// --- [VALUES] --------------------------------------------------------------------------

#define SURFACE_FIELDS(APPLY) \
    APPLY(material_reading) \
    APPLY(material_identity) \
    APPLY(material_shelter) \
    APPLY(material_curvature) \
    APPLY(material_facing) \
    APPLY(material_edge) \
    APPLY(material_piece_side) \
    APPLY(material_patches) \
    APPLY(material_vine_reading) \
    APPLY(material_wheel_paths) \
    APPLY(material_lift_joints) \
    APPLY(material_setting)
