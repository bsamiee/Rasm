#pragma once

#include "../../shading/parameter.h"
#include "../stage.h"
#include "../structure/relief.h"
#include "../structure/solids.h"
#include "../weathering/frost.h"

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
