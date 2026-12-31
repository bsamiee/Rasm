#include <metal_stdlib>

#include "graphics/effects/effect.h"
#include "graphics/shading/fields/values.h"

#include "view.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto drawn(const thread field_value& shown, const Site) -> float4 { return float4(shown.value); }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_EFFECT(field_value);
INSTANTIATE_VIEW(field_value);
