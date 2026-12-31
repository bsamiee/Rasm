#include "graphics/materials/forming.h"

#include "rammed.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_rammed_earth, &material_rammed_earth::form, &material_rammed_earth::ties);
MATERIAL_SPACINGS(material_rammed_earth);
