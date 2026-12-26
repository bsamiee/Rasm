#include "graphics/materials/program.h"
#include "graphics/materials/weathering/exposure.h"
#include "graphics/materials/weathering/frost.h"
#include "graphics/materials/weathering/growth.h"
#include "graphics/materials/weathering/handling.h"
#include "graphics/materials/weathering/leaks.h"
#include "graphics/materials/weathering/liquids.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [HANDLING_AND_DEPOSITS]

MATERIAL_STAGE(material_scratches);
MATERIAL_JOIN(material_stripping);
MATERIAL_STAGE(material_fingerprints);
MATERIAL_STAGE(material_condensation);
MATERIAL_STAGE(material_dust);

// --- [ENVIRONMENTAL_EXPOSURE]

MATERIAL_STAGE(material_weathering);
MATERIAL_STAGE(material_frost);
MATERIAL_STAGE(material_growth);
MATERIAL_STAGE(material_leaks);
MATERIAL_STAGE(material_liquid);
