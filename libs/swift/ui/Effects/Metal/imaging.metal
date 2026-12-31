#include "graphics/effects/imaging/camera.h"
#include "graphics/effects/imaging/film.h"
#include "graphics/effects/imaging/pictures.h"
#include "graphics/effects/imaging/scaled_colors.h"
#include "graphics/effects/imaging/warping.h"

#include "view.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [PICTURES]

INSTANTIATE_VIEW(effect_image);
INSTANTIATE_VIEW(effect_alpha_outline);
INSTANTIATE_VIEW(effect_grade);
INSTANTIATE_VIEW(effect_scaled);
INSTANTIATE_VIEW(effect_display);
INSTANTIATE_VIEW(imaging_mosaic);
INSTANTIATE_VIEW(imaging_glyph_page);
INSTANTIATE_VIEW(imaging_glitch_settings);
INSTANTIATE_VIEW(imaging_gain_map);
INSTANTIATE_VIEW(imaging_edge_matte);
INSTANTIATE_VIEW(imaging_deband);
INSTANTIATE_VIEW(imaging_antialias);
INSTANTIATE_VIEW(imaging_guided);
INSTANTIATE_VIEW(imaging_nearby_tone);
INSTANTIATE_VIEW(imaging_adaptive_sharpen);
INSTANTIATE_VIEW(imaging_kuwahara);
INSTANTIATE_VIEW(imaging_hatching);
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
