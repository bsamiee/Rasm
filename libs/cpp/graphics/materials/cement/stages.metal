#include "graphics/materials/forming.h"

#include "concrete.h"
#include "printed.h"
#include "terrazzo.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_concrete, &material_concrete::form, &material_concrete::lifts, &material_concrete::ties, &material_concrete::air, &material_concrete::batches);
MATERIAL_STAGE(material_lifts);
MATERIAL_SPACINGS(material_lifts);
MATERIAL_SPACINGS(material_ties);

MATERIAL_STAGE(material_printed_wall);
MATERIAL_SPACINGS(material_printed_wall);

MATERIAL_STAGE(material_terrazzo);
