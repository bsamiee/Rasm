#include "film.h"
#include "graphics/effects/effect.h"
#include "pictures.h"
#include "warping.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [PICTURES]

INSTANTIATE_EFFECT(effect_image);
INSTANTIATE_EFFECT(effect_grade);
INSTANTIATE_EFFECT(effect_flat_panel);
INSTANTIATE_NAMED_EFFECT("effect_gain_decode", Gain_decode);
INSTANTIATE_NAMED_EFFECT("effect_deband", Deband);
INSTANTIATE_NAMED_EFFECT("effect_antialias", Antialias);

// --- [FILM]

INSTANTIATE_EFFECT(effect_worn_film);

// --- [WARPS]

INSTANTIATE_EFFECT(effect_warp);
INSTANTIATE_EFFECT(effect_ripples);
INSTANTIATE_EFFECT(effect_sort);
INSTANTIATE_EFFECT(effect_emboss);
