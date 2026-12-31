#include "graphics/materials/forming.h"

#include "application.h"
#include "embossing.h"
#include "engraving.h"
#include "filling.h"
#include "impressions.h"
#include "tool_marks.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_LOSS(material_abrasion);
MATERIAL_STAGE(material_application);
MATERIAL_LOSS(material_engraving, &material_engraving::figure, &material_engraving::chips);
MATERIAL_LOSS(material_etching);
MATERIAL_STAGE(material_filling);
MATERIAL_STAGE(material_imprints, &material_imprints::breaking);
MATERIAL_STAGE(material_oiling);
MATERIAL_STAGE(material_pressing);
MATERIAL_LOSS(material_scratches);
MATERIAL_STAGE(material_stamping);
MATERIAL_STAGE(material_tracks, &material_tracks::breaking);
MATERIAL_STAGE(material_tread_face);
MATERIAL_SPACINGS(material_application);
MATERIAL_SPACINGS(material_shapes);
MATERIAL_SPAN(material_indenter);
