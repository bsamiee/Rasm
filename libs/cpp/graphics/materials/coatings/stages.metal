#include "graphics/materials/forming.h"

#include "beads.h"
#include "dye.h"
#include "gilding.h"
#include "paint.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_beads);
MATERIAL_STAGE(material_dye);
MATERIAL_STAGE(material_metal_leaf);
MATERIAL_STAGE(material_paint, &material_paint::loss);
MATERIAL_SPAN(material_film);
