#include "corrosion.h"
#include "finishes.h"
#include "graphics/materials/program.h"
#include "painted.h"
#include "treated.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_corrosion);
MATERIAL_STAGE(material_painted_metal);
MATERIAL_STAGE(material_finish);
MATERIAL_STAGE(material_metal_finish);
MATERIAL_STAGE(material_parting_line);
MATERIAL_STAGE(material_glow);
MATERIAL_STAGE(material_heat_tint);
MATERIAL_STAGE(material_treated_metal);
