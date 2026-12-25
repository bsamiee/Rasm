#include "graphics/materials/program.h"
#include "graphics/materials/metals/alloys.h"
#include "graphics/materials/metals/corrosion.h"
#include "graphics/materials/metals/finishes.h"
#include "graphics/materials/metals/painted.h"
#include "graphics/materials/metals/liquid.h"
#include "graphics/materials/metals/mail.h"
#include "graphics/materials/metals/pattern_welding.h"
#include "graphics/materials/metals/sheet.h"
#include "graphics/materials/metals/spangle.h"
#include "graphics/materials/metals/treated.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_grains);
MATERIAL_STAGE(material_tarnish);
MATERIAL_STAGE(material_alloy);
MATERIAL_STAGE(material_metal);
MATERIAL_STAGE(material_corrosion);
MATERIAL_STAGE(material_painted_metal);
MATERIAL_STAGE(material_finish);
MATERIAL_STAGE(material_spangle);
MATERIAL_STAGE(material_molten);
MATERIAL_STAGE(material_profile);
MATERIAL_STAGE(material_stamping);
MATERIAL_STAGE(material_mesh);
MATERIAL_STAGE(material_dents);
MATERIAL_STAGE(material_weld);
MATERIAL_STAGE(material_sheet_metal);
MATERIAL_STAGE(material_pattern_weld);
MATERIAL_STAGE(material_pattern_welded_steel);
MATERIAL_STAGE(material_glow);
MATERIAL_STAGE(material_treated_metal);
MATERIAL_STAGE(material_mail);
