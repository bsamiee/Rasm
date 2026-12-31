#include "graphics/materials/forming.h"

#include "damp.h"
#include "deposits.h"
#include "exposure.h"
#include "fading.h"
#include "frost.h"
#include "growth.h"
#include "liquids.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_LOSS(material_community);
MATERIAL_STAGE(material_condensation);
MATERIAL_STAGE(material_dust);
MATERIAL_STAGE(material_eaves);
MATERIAL_STAGE(material_fading);
MATERIAL_STAGE(material_fingerprints);
MATERIAL_STAGE(material_frost);
MATERIAL_LOSS(material_frost_damage);
MATERIAL_LOSS(material_growth);
MATERIAL_STAGE(material_leaks);
MATERIAL_STAGE(material_liquid);
MATERIAL_LOSS(material_rising_damp);
MATERIAL_STAGE(material_stain);
MATERIAL_LOSS(material_vines);
MATERIAL_LOSS(material_weathering);
MATERIAL_LOSS(material_wiping);
