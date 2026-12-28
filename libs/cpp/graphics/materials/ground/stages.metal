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
MATERIAL_STAGE(material_lava);
MATERIAL_STAGE(material_litter);
MATERIAL_STAGE(material_snow);
MATERIAL_LOSS(material_thaw);
