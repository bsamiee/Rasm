#include "granite.h"
#include "graphics/materials/forming.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_granite, &material_granite::slabs, &material_granite::layering, &material_granite::foliation);
