#include "graphics/materials/metals/corrosion.h"
#include "graphics/materials/metals/finishes.h"
#include "graphics/materials/metals/painted.h"
#include "graphics/materials/metals/treated.h"
#include "graphics/materials/program.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_corrosion);
MATERIAL_STAGE(material_painted_metal);
MATERIAL_STAGE(material_finish);
MATERIAL_STAGE(material_glow);
MATERIAL_STAGE(material_treated_metal);
