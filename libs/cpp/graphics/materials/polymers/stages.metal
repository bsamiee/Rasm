#include "aging.h"
#include "composites.h"
#include "compounds.h"
#include "foams.h"
#include "graphics/materials/forming.h"
#include "graphics/materials/stated_steps.h"
#include "molding.h"
#include "pressing.h"
#include "printing.h"
#include "sheeting.h"
#include "tires.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_stress_whitening);
MATERIAL_STAGE(material_photoaging);
MATERIAL_STAGE(material_bloom);
MATERIAL_STAGE(material_chips);
MATERIAL_STAGE(material_composite);
MATERIAL_STAGE(material_compound);
MATERIAL_STAGE(material_foaming);
MATERIAL_STAGE(material_embossing);
MATERIAL_STAGE(material_molding);
MATERIAL_STAGE(material_granules);
MATERIAL_STAGE(material_printing);
MATERIAL_STAGE(material_sheeting);
MATERIAL_STAGE(material_register);
MATERIAL_STAGE(material_tire_face);
MATERIAL_SPACINGS(material_composite);
MATERIAL_SPACINGS(material_sheeting);
