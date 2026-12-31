#include "graphics/materials/forming.h"

#include "chipping.h"
#include "detachment.h"
#include "fractures.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_LOSS(material_chipping);
MATERIAL_BREAK(material_fractures, &material_fractures::star);
MATERIAL_LOSS(material_rind);
MATERIAL_BREAK(material_shrinkage);
