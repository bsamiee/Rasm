#include "bed.h"
#include "graphics/materials/program.h"
#include "lava.h"
#include "litter.h"
#include "patching.h"
#include "snow.h"
#include "tracks.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_bed);
MATERIAL_STAGE(material_bedform);
MATERIAL_STAGE(material_tracks);
MATERIAL_JOIN(material_patching);
MATERIAL_STAGE(material_lava);
MATERIAL_STAGE(material_litter);
MATERIAL_STAGE(material_snow);
