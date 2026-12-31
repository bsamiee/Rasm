#include "graphics/materials/forming.h"

#include "bed.h"
#include "lava.h"
#include "litter.h"
#include "snow.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_bed, &material_bed::stones);
MATERIAL_STAGE(material_lava, &material_lava::folds, &material_lava::cracks, &material_lava::toes);
MATERIAL_STAGE(material_litter, &material_litter::leaves, &material_litter::debris);
MATERIAL_STAGE(material_snow);
MATERIAL_SPAN(material_snow);
MATERIAL_LOSS(material_thaw);
