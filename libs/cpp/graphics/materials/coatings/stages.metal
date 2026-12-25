#include "graphics/materials/program.h"
#include "graphics/materials/coatings/beads.h"
#include "graphics/materials/coatings/dye.h"
#include "graphics/materials/coatings/films.h"
#include "graphics/materials/coatings/gilding.h"
#include "graphics/materials/coatings/paint.h"
#include "graphics/materials/coatings/strokes.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_beads);
MATERIAL_STAGE(material_dye);
MATERIAL_STAGE(material_fading);
MATERIAL_STAGE(material_coating);
MATERIAL_STAGE(material_flakes);
MATERIAL_STAGE(material_metal_leaf);
MATERIAL_STAGE(material_gilding);
MATERIAL_STAGE(material_paint);
MATERIAL_STAGE(material_strokes);
MATERIAL_STAGE(material_stain);
