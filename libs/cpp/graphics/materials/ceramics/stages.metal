#include "fired_clay.h"
#include "glazing.h"
#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/forming.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_matrix);
MATERIAL_STAGE(material_spots);
MATERIAL_STAGE(material_fired_clay, &material_fired_clay::figures, &material_fired_clay::perforations);
MATERIAL_STAGE(material_ceramic_glazing, &material_ceramic_glazing::decorations);
MATERIAL_SPACINGS(material_ceramic_glazing);
