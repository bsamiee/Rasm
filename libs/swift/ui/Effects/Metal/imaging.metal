#include "graphics/effects/imaging/pictures.h"
#include "graphics/effects/imaging/warping.h"
#include "view.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [PICTURES]

INSTANTIATE_VIEW(effect_grade);
INSTANTIATE_VIEW(effect_flat_panel);
INSTANTIATE_NAMED_VIEW("effect_gain_decode_view", Gain_decode);
INSTANTIATE_NAMED_VIEW("effect_deband_view", Deband);
INSTANTIATE_NAMED_VIEW("effect_antialias_view", Antialias);
INSTANTIATE_NAMED_VIEW("nearby_guided", Imaging_guided);
INSTANTIATE_NAMED_VIEW("nearby_tone", Nearby_tone);
INSTANTIATE_NAMED_VIEW("engraving", Engraving);
INSTANTIATE_VIEW(imaging_blur);
INSTANTIATE_VIEW(imaging_path_blur);
INSTANTIATE_VIEW(imaging_defocus_view);
INSTANTIATE_VIEW(imaging_diffraction_view);

// --- [WARPS]

INSTANTIATE_VIEW(effect_warp);
INSTANTIATE_VIEW(effect_ripples);
INSTANTIATE_VIEW(Spans_parameters);
INSTANTIATE_VIEW(effect_emboss);
