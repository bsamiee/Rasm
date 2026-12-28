#include "graphics/materials/forming.h"
#include "types.h"

INSTANTIATE_KERNEL("material_fields", material_fields, void FIELD_KINDS(FIELD_TYPE_AFTER) SURFACE_FIELDS(SURFACE_FIELD_AFTER));
