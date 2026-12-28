#include "graphics/effects/imaging/camera.h"
#include "graphics/effects/imaging/film.h"
#include "graphics/effects/imaging/pictures.h"
#include "graphics/effects/imaging/warping.h"
#include "view.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [PICTURES]

INSTANTIATE_VIEW(effect_image);
INSTANTIATE_VIEW(effect_alpha_outline);
INSTANTIATE_VIEW(effect_grade);
INSTANTIATE_VIEW(effect_display);
INSTANTIATE_VIEW(imaging_mosaic);
INSTANTIATE_VIEW(imaging_glyph_page);
INSTANTIATE_VIEW(Glitch);
INSTANTIATE_VIEW(imaging_gain_map);
INSTANTIATE_VIEW(Edge_matte);
INSTANTIATE_VIEW(Deband);
INSTANTIATE_VIEW(Antialias);
INSTANTIATE_VIEW(Imaging_guided);
INSTANTIATE_VIEW(Nearby_tone);
INSTANTIATE_VIEW(Adaptive_sharpen_parameters);
INSTANTIATE_VIEW(imaging_kuwahara);
INSTANTIATE_VIEW(Hatching);
INSTANTIATE_VIEW(imaging_blur);
INSTANTIATE_VIEW(imaging_path_blur);

// --- [CAMERA]

INSTANTIATE_VIEW(effect_defocus);
INSTANTIATE_VIEW(imaging_diffraction_view);
INSTANTIATE_VIEW(effect_glare);
INSTANTIATE_VIEW(effect_shafts);
INSTANTIATE_VIEW(effect_flare);

// --- [FILM]

INSTANTIATE_VIEW(effect_worn_film);

// --- [WARPS]

INSTANTIATE_VIEW(effect_warp);
INSTANTIATE_VIEW(effect_ripples);
INSTANTIATE_VIEW(effect_sort);
INSTANTIATE_VIEW(effect_emboss);
