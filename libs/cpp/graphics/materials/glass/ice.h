#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/solids.h"
#include "graphics/materials/weathering/frost.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.5F) material_ice {
    material_solid block;
    material_frost frost;
    STAGE
} material_ice;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_ice::operator()(const Surface_state held) const -> Surface_state { return Formed<material_ice, &material_ice::block, &material_ice::frost>{*this}(held); }

#endif
