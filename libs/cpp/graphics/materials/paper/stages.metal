#include "aging.h"
#include "crumpling.h"
#include "finishing.h"
#include "folds.h"
#include "graphics/materials/program.h"
#include "impression.h"
#include "marbling.h"
#include "mounting.h"
#include "sheet.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_paper);
MATERIAL_STAGE(material_paper_coating);
MATERIAL_STAGE(material_calendering);
MATERIAL_STAGE(material_marbling);
MATERIAL_STAGE(material_impression);
MATERIAL_STAGE(material_folded);
MATERIAL_STAGE(material_crumpling);
MATERIAL_STAGE(material_cockling);
MATERIAL_STAGE(material_paper_aging);
MATERIAL_STAGE(material_foxing);
MATERIAL_JOIN(material_mounting);
