#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/solids.h"
#include "shell.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.1F) material_translucent {
    material_solid body;
    material_nacre nacre MEANING("Tablets that line its face");
    STAGE
} material_translucent;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_translucent::operator()(const Surface_state held) const -> Surface_state {
    return Formed<material_translucent, &material_translucent::body, &material_translucent::nacre>{*this}(held);
}

#endif
