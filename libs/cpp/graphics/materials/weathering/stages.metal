#include "abrasion.h"
#include "damp.h"
#include "exposure.h"
#include "fading.h"
#include "frost.h"
#include "graphics/materials/program.h"
#include "growth.h"
#include "handling.h"
#include "leaks.h"
#include "liquids.h"
#include "soiling.h"
#include "stains.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [HANDLING]

MATERIAL_LOSS(material_abrasion);
MATERIAL_LOSS(material_scratches);
MATERIAL_JOIN(material_stripping);
MATERIAL_STAGE(material_fingerprints);
MATERIAL_STAGE(material_dust);
MATERIAL_LOSS(material_wiping);

// --- [ENVIRONMENTAL_EXPOSURE]

MATERIAL_STAGE(material_weathering);
MATERIAL_STAGE(material_fading);
MATERIAL_LOSS(material_rising_damp);
MATERIAL_STAGE(material_frost);
MATERIAL_LOSS(material_frost_damage);
MATERIAL_STAGE(material_growth);
MATERIAL_STAGE(material_community);
MATERIAL_STAGE(material_leaks);
MATERIAL_STAGE(material_liquid);
MATERIAL_STAGE(material_condensation);
MATERIAL_STAGE(material_stain);
