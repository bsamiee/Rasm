#include "graphics/materials/forming.h"
#include "graphics/materials/stated_steps.h"
#include "hairs.h"
#include "knit.h"
#include "weave.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_hairs);
MATERIAL_STAGE(material_knit);
MATERIAL_SPACINGS(material_knit);
MATERIAL_STAGE(material_weave);
MATERIAL_SPACINGS(material_weave);
