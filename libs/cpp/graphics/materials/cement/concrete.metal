#include "concrete.h"
#include "graphics/materials/forming.h"
#include "graphics/materials/stated_steps.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_concrete,
    &material_concrete::form,
    &material_concrete::lifts,
    &material_concrete::ties,
    &material_concrete::skin,
    &material_concrete::cracks,
    &material_concrete::joints,
    &material_concrete::washing,
    &material_concrete::batches);

MATERIAL_SPACINGS(material_lifts);
MATERIAL_SPACINGS(material_ties);
MATERIAL_SPACINGS(material_sawn_joints);
