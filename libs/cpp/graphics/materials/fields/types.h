#pragma once

#include "graphics/materials/structure/lanes.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/materials/weathering/vines.h"
#include "identity.h"
#include "place.h"
#include "reading.h"
#include "surroundings.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/evaluation.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

#define SURFACE_FIELDS(APPLY) \
    APPLY(material_reading) \
    APPLY(material_identity) \
    APPLY(material_shelter) \
    APPLY(material_curvature) \
    APPLY(material_facing) \
    APPLY(material_edge) \
    APPLY(material_patches) \
    APPLY(material_vine_reading) \
    APPLY(material_wheel_paths) \
    APPLY(material_setting)

#ifdef __METAL_VERSION__

#define SURFACE_FIELD_AFTER(type) , type

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto surface_fields() -> Field_types<void FIELD_KINDS(FIELD_TYPE_AFTER) SURFACE_FIELDS(SURFACE_FIELD_AFTER)> { return {}; }

#endif
