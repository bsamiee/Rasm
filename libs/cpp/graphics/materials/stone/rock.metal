#include "graphics/materials/forming.h"

#include "rock.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_rock,
    &material_rock::slabs,
    &material_rock::motions,
    &material_rock::veins,
    &material_rock::growth,
    &material_rock::mottle,
    &material_rock::veils,
    &material_rock::partings,
    &material_rock::inclusions,
    &material_rock::stain,
    &material_rock::splitting);

MATERIAL_SPACINGS(material_slabs);
