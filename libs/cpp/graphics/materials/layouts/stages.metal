#include "graphics/materials/program.h"
#include "graphics/materials/stated_steps.h"
#include "joints.h"
#include "unit_finish.h"
#include "units.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_units);
MATERIAL_SPACINGS(material_units);
MATERIAL_STAGE(material_pointing);
MATERIAL_JOIN(material_joint_filler);
MATERIAL_STAGE(material_bevel);
MATERIAL_STAGE(material_unit_variety);
MATERIAL_STAGE(material_shade_variation);
