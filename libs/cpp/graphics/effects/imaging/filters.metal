#include <metal_stdlib>

#include "filters.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_NAMED_EFFECT("effect_deband", Deband);
INSTANTIATE_NAMED_EFFECT("effect_antialias", Antialias);
