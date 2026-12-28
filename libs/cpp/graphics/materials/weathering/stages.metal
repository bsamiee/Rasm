#include "abrasion.h"
#include "damp.h"
#include "exposure.h"
#include "fading.h"
#include "frost.h"
#include "graphics/materials/forming.h"
#include "growth.h"
#include "leaks.h"
#include "liquids.h"
#include "soiling.h"
#include "stains.h"
#include "vines.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [HANDLING]

MATERIAL_LOSS(material_abrasion);
MATERIAL_LOSS(material_scratches);
MATERIAL_STAGE(material_fingerprints);
MATERIAL_STAGE(material_dust);
MATERIAL_LOSS(material_wiping);

// --- [ENVIRONMENTAL_EXPOSURE]

MATERIAL_LOSS(material_weathering);
MATERIAL_STAGE(material_eaves);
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
MATERIAL_STAGE(material_vines);
