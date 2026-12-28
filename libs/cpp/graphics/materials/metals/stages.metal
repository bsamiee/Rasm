#include "alloys.h"
#include "corrosion.h"
#include "finishes.h"
#include "graphics/materials/forming.h"
#include "heat.h"
#include "mail.h"
#include "pattern_welding.h"
#include "protective_paint.h"
#include "sheet.h"
#include "solidification.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_alloy);
MATERIAL_STAGE(material_corrosion);
MATERIAL_STAGE(material_glow);
MATERIAL_STAGE(material_grain_structure);
MATERIAL_STAGE(material_heat_tint);
MATERIAL_STAGE(material_mail);
MATERIAL_SPACINGS(material_mail);
MATERIAL_STAGE(material_mesh);
MATERIAL_SPACINGS(material_mesh);
MATERIAL_LOSS(material_metal_finish);
MATERIAL_SPACINGS(material_metal_finish);
MATERIAL_STAGE(material_parting_line);
MATERIAL_SPACINGS(material_parting_line);
MATERIAL_STAGE(material_pattern_weld);
MATERIAL_SPACINGS(material_pattern_weld);
MATERIAL_STAGE(material_pool);
MATERIAL_STAGE(material_profile);
MATERIAL_SPACINGS(material_profile);
MATERIAL_STAGE(material_protective_paint, &material_protective_paint::leaks);
MATERIAL_STAGE(material_stamping);
MATERIAL_SPACINGS(material_stamping);
MATERIAL_STAGE(material_tarnish);
MATERIAL_STAGE(material_weld);
MATERIAL_SPACINGS(material_weld);
