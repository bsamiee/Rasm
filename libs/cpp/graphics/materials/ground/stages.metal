#include "bed.h"
#include "graphics/materials/forming.h"
#include "lava.h"
#include "litter.h"
#include "patching.h"
#include "snow.h"
#include "tracks.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_bed, &material_bed::binder, &material_bed::layer, &material_bed::skin, &material_bed::cracks, &material_bed::crust);
MATERIAL_STAGE(material_tracks);
MATERIAL_STAGE(material_patching);
MATERIAL_STAGE(material_lava, &material_lava::folds, &material_lava::cracks, &material_lava::toes);
MATERIAL_STAGE(material_litter, &material_litter::leaves, &material_litter::debris);
MATERIAL_STAGE(material_snow);
MATERIAL_LOSS(material_thaw);
