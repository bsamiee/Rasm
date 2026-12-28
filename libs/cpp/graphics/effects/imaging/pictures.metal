#include "camera.h"
#include "film.h"
#include "graphics/effects/effect.h"
#include "pictures.h"
#include "warping.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [PICTURES]

INSTANTIATE_EFFECT(effect_image);
INSTANTIATE_EFFECT(effect_alpha_outline);
INSTANTIATE_EFFECT(effect_grade);
INSTANTIATE_EFFECT(effect_display);
INSTANTIATE_EFFECT(imaging_gain_map);
INSTANTIATE_EFFECT(Adaptive_sharpen_parameters);
INSTANTIATE_EFFECT(Edge_matte);
INSTANTIATE_EFFECT(Deband);
INSTANTIATE_EFFECT(Antialias);
INSTANTIATE_EFFECT(Hatching);
INSTANTIATE_EFFECT(Glitch);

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
