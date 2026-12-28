#include "bark.h"
#include "culm.h"
#include "graphics/materials/program.h"
#include "graphics/materials/structure/layering.h"
#include "graphics/shading/parameter.h"
#include "log.h"
#include "panels.h"
#include "sawing.h"
#include "timber.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_bark);
MATERIAL_STAGE(material_culm);
MATERIAL_STAGE(material_poles);
MATERIAL_STAGE(material_sawing);
MATERIAL_STAGE(material_log);
MATERIAL_STAGE(material_timber);
MATERIAL_STAGE(material_charring);
MATERIAL_STAGE(material_greying);
MATERIAL_STAGE(material_oiling);
MATERIAL_STAGE(material_strand_board);
MATERIAL_STAGE(material_plywood);
