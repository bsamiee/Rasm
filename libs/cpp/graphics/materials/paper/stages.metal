#include "graphics/materials/forming.h"

#include "aging.h"
#include "corrugation.h"
#include "impression.h"
#include "marbling.h"
#include "sheet.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_paper);
MATERIAL_SPACINGS(material_paper);
MATERIAL_STAGE(material_paper_coating);
MATERIAL_STAGE(material_marbling);
MATERIAL_STAGE(material_impression);
MATERIAL_STAGE(material_printed_sheet);
MATERIAL_STAGE(material_corrugation);
MATERIAL_SPACINGS(material_corrugation);
MATERIAL_STAGE(material_board_edge);
MATERIAL_STAGE(material_book_block);
MATERIAL_STAGE(material_cockling);
MATERIAL_STAGE(material_foxing);
