#include "acoustic.h"
#include "drywall.h"
#include "graphics/materials/program.h"
#include "plaster.h"
#include "printed.h"
#include "rammed_earth.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_acoustic_tile);
MATERIAL_STAGE(material_drywall);
MATERIAL_STAGE(material_plaster_coat);
MATERIAL_STAGE(material_plaster);
MATERIAL_STAGE(material_printed_concrete);
MATERIAL_STAGE(material_rammed_earth);
