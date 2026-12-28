#include "finishing.h"
#include "graphics/materials/forming.h"
#include "graphics/materials/stated_steps.h"
#include "hairs.h"
#include "knit.h"
#include "laid_work.h"
#include "netting.h"
#include "pile.h"
#include "plaiting.h"
#include "sequins.h"
#include "stitching.h"
#include "weave.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_beadwork);
MATERIAL_STAGE(material_drawn_cloth);
MATERIAL_STAGE(material_hairs);
MATERIAL_STAGE(material_knit);
MATERIAL_SPACINGS(material_knit);
MATERIAL_STAGE(material_laid_work);
MATERIAL_SPACINGS(material_laid_work);
MATERIAL_STAGE(material_netting);
MATERIAL_SPACINGS(material_netting);
MATERIAL_STAGE(material_pile);
MATERIAL_STAGE(material_pilling);
MATERIAL_STAGE(material_plaiting);
MATERIAL_SPACINGS(material_plaiting);
MATERIAL_STAGE(material_quilting);
MATERIAL_STAGE(material_sequins);
MATERIAL_SPACINGS(material_sequins);
MATERIAL_STAGE(material_stitching);
MATERIAL_SPACINGS(material_stitching);
MATERIAL_STAGE(material_weave);
MATERIAL_SPACINGS(material_weave);
