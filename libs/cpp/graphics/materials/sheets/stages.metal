#include "graphics/materials/forming.h"

#include "folding.h"
#include "mounting.h"
#include "tension.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_folding);
MATERIAL_STAGE(material_tearing);
MATERIAL_STAGE(material_mounting);
MATERIAL_STAGE(material_tension);
