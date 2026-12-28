#include "decoration.h"
#include "edge.h"
#include "fluorescence.h"
#include "glazing.h"
#include "graphics/materials/program.h"
#include "ice.h"
#include "impact.h"
#include "mirror.h"
#include "photovoltaic.h"
#include "sheet.h"
#include "temper.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_wires);
MATERIAL_STAGE(material_fluorescence);
MATERIAL_STAGE(material_glass_edge);
MATERIAL_STAGE(material_temper);
MATERIAL_STAGE(material_glass_frosting);
MATERIAL_STAGE(material_glass_film);
MATERIAL_STAGE(material_glass_enamel);
MATERIAL_STAGE(material_silvering);
MATERIAL_STAGE(material_glass);
MATERIAL_STAGE(material_glazing);
MATERIAL_STAGE(material_ice);
MATERIAL_STAGE(material_photovoltaic);
MATERIAL_STAGE(material_impact);
