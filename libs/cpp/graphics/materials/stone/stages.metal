#include "graphics/materials/forming.h"

#include "dressing.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_LOSS(material_dressing, &material_dressing::blades, &material_dressing::blows, &material_dressing::margin, &material_dressing::breaking);
