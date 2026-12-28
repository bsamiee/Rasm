#include "chipping.h"
#include "detachment.h"
#include "fractures.h"
#include "graphics/materials/forming.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_LOSS(material_chipping);
MATERIAL_LOSS(material_fractures, &material_fractures::star);
MATERIAL_LOSS(material_rind);
MATERIAL_LOSS(material_shrinkage);
