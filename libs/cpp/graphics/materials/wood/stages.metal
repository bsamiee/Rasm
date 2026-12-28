#include "bark.h"
#include "culm.h"
#include "finishing.h"
#include "graphics/materials/forming.h"
#include "graphics/materials/stated_steps.h"
#include "graphics/materials/structure/layering.h"
#include "graphics/shading/parameter.h"
#include "log.h"
#include "nailing.h"
#include "panels.h"
#include "sawing.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_bark);
MATERIAL_STAGE(material_culm);
MATERIAL_STAGE(material_poles);
MATERIAL_SPACINGS(material_poles);
MATERIAL_STAGE(material_lashing);
MATERIAL_SPACINGS(material_lashing);
MATERIAL_STAGE(material_sawing);
MATERIAL_SPACINGS(material_sawing);
MATERIAL_STAGE(material_log);
MATERIAL_LOSS(material_tooling);
MATERIAL_LOSS(material_charring);
MATERIAL_LOSS(material_greying);
MATERIAL_STAGE(material_oiling);
MATERIAL_STAGE(material_nailing);
MATERIAL_STAGE(material_panel);
