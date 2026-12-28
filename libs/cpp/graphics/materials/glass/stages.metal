#include "decoration.h"
#include "edge.h"
#include "fluorescence.h"
#include "glazing.h"
#include "graphics/materials/forming.h"
#include "graphics/materials/stated_steps.h"
#include "mirror.h"
#include "sheet.h"
#include "temper.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_wires);
MATERIAL_SPACINGS(material_wires);
MATERIAL_STAGE(material_fluorescence);
MATERIAL_STAGE(material_glass_edge);
MATERIAL_STAGE(material_temper);
MATERIAL_SPACINGS(material_temper);
MATERIAL_SPACINGS(material_glass_screen);
MATERIAL_STAGE(material_etching);
MATERIAL_STAGE(material_glass_film);
MATERIAL_STAGE(material_glass_enamel);
MATERIAL_STAGE(material_silvering);
MATERIAL_STAGE(material_glass);
MATERIAL_STAGE(material_glazing);
