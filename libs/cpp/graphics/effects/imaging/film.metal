#include <metal_stdlib>

#include "film.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_NAMED_EFFECT("effect_light_leak", Light_leak);
INSTANTIATE_NAMED_EFFECT("effect_picture_grain", Picture_grain);
INSTANTIATE_NAMED_EFFECT("effect_film_damage", Film_damage);
INSTANTIATE_NAMED_EFFECT("effect_film_gate", Film_gate);
