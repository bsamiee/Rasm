#include <metal_stdlib>

#include "graphics/effects/imaging/film.h"
#include "view.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_NAMED_VIEW("effect_light_leak_view", Light_leak);
INSTANTIATE_NAMED_VIEW("effect_picture_grain_view", Picture_grain);
INSTANTIATE_NAMED_VIEW("effect_film_damage_view", Film_damage);
INSTANTIATE_NAMED_VIEW("effect_film_gate_view", Film_gate);
