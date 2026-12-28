#include "camera.h"
#include "film.h"
#include "graphics/effects/effect.h"
#include "pictures.h"
#include "warping.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [PICTURES]

INSTANTIATE_EFFECT(effect_image);
INSTANTIATE_EFFECT(effect_grade);
INSTANTIATE_EFFECT(effect_display);
INSTANTIATE_NAMED_EFFECT("effect_gain_decode", Gain_decode);
INSTANTIATE_EFFECT(Adaptive_sharpen_parameters);
INSTANTIATE_NAMED_EFFECT("effect_edge_matte", Edge_matte);
INSTANTIATE_NAMED_EFFECT("effect_deband", Deband);
INSTANTIATE_NAMED_EFFECT("effect_antialias", Antialias);
INSTANTIATE_NAMED_EFFECT("effect_hatching", Hatching);
INSTANTIATE_NAMED_EFFECT("effect_glitch", Glitch);

// --- [CAMERA]

INSTANTIATE_EFFECT(effect_shafts);
INSTANTIATE_EFFECT(effect_flare);

// --- [FILM]

INSTANTIATE_EFFECT(effect_worn_film);

// --- [WARPS]

INSTANTIATE_EFFECT(effect_warp);
INSTANTIATE_EFFECT(effect_ripples);
INSTANTIATE_EFFECT(effect_sort);
INSTANTIATE_EFFECT(effect_emboss);
