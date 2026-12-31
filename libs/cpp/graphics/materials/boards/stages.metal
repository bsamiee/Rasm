#include "graphics/materials/forming.h"

#include "acoustic.h"
#include "drywall.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_acoustic_tile, &material_acoustic_tile::wool);
MATERIAL_STAGE(material_drywall, &material_drywall::cracks, &material_drywall::loss);
