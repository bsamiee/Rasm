#include "application.h"
#include "chipping.h"
#include "crests.h"
#include "detachment.h"
#include "embossing.h"
#include "engraving.h"
#include "filling.h"
#include "folding.h"
#include "fractures.h"
#include "graphics/materials/forming.h"
#include "impressions.h"
#include "layering.h"
#include "mounting.h"
#include "nap.h"
#include "shrinkage.h"
#include "solids.h"
#include "tension.h"
#include "tool_marks.h"
#include "treads.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_LOSS(material_abrasion);
MATERIAL_STAGE(material_application);
MATERIAL_LOSS(material_chipping);
MATERIAL_STAGE(material_crests);
MATERIAL_LOSS(material_engraving, &material_engraving::figure, &material_engraving::chips);
MATERIAL_LOSS(material_etching);
MATERIAL_STAGE(material_filling);
MATERIAL_STAGE(material_folding);
MATERIAL_STAGE(material_tearing);
MATERIAL_STAGE(material_flow);
MATERIAL_LOSS(material_fractures, &material_fractures::star);
MATERIAL_STAGE(material_imprints, &material_imprints::breaking);
MATERIAL_LOSS(material_rind);
MATERIAL_STAGE(material_mounting);
MATERIAL_STAGE(material_nap);
MATERIAL_STAGE(material_oiling);
MATERIAL_STAGE(material_pressing);
MATERIAL_LOSS(material_scratches);
MATERIAL_LOSS(material_shrinkage);
MATERIAL_STAGE(material_stamping);
MATERIAL_STAGE(material_tracks, &material_tracks::breaking);
MATERIAL_STAGE(material_face);
MATERIAL_STAGE(material_zoning);
MATERIAL_STAGE(material_inclusions);
MATERIAL_STAGE(material_clefts);
MATERIAL_STAGE(material_backing);
MATERIAL_STAGE(material_solid);
MATERIAL_STAGE(material_tension);
MATERIAL_STAGE(material_tread_face);
MATERIAL_SPACINGS(material_application);
MATERIAL_SPACINGS(material_shapes);
MATERIAL_SPACINGS(material_crests);
