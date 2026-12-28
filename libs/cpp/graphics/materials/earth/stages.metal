#include "graphics/materials/forming.h"
#include "graphics/materials/stated_steps.h"
#include "mud.h"
#include "rammed.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_mud);
MATERIAL_STAGE(material_rammed_earth, &material_rammed_earth::form, &material_rammed_earth::ties, &material_rammed_earth::settlement);

MATERIAL_SPACINGS(material_rammed_earth);
