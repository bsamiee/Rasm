#include "graphics/materials/program.h"
#include "graphics/materials/glass/glazing.h"
#include "graphics/materials/glass/ice.h"
#include "graphics/materials/glass/impact.h"
#include "graphics/materials/glass/photovoltaic.h"
#include "graphics/materials/glass/sheet.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_wires);
MATERIAL_STAGE(material_glass_coating);
MATERIAL_STAGE(material_glass);
MATERIAL_STAGE(material_glazing);
MATERIAL_STAGE(material_ice);
MATERIAL_STAGE(material_photovoltaic);
MATERIAL_STAGE(material_impact);
