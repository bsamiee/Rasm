#include "aging.h"
#include "corrugation.h"
#include "finishing.h"
#include "graphics/materials/forming.h"
#include "graphics/materials/stated_steps.h"
#include "impression.h"
#include "marbling.h"
#include "mounting.h"
#include "sheet.h"
#include "tearing.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_paper);
MATERIAL_SPACINGS(material_paper);
MATERIAL_STAGE(material_paper_coating);
MATERIAL_STAGE(material_calendering);
MATERIAL_STAGE(material_marbling);
MATERIAL_STAGE(material_impression);
MATERIAL_STAGE(material_tearing);
MATERIAL_STAGE(material_corrugation);
MATERIAL_STAGE(material_board_edge);
MATERIAL_STAGE(material_cockling);
MATERIAL_STAGE(material_paper_aging);
MATERIAL_STAGE(material_foxing);
MATERIAL_STAGE(material_mounting);
