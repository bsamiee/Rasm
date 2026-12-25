#include <metal_stdlib>

#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/shading/instantiation.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_KERNEL("pyramid_mean", image_levels, pyramids::Reduction<pyramids::unchanged, pyramids::unchanged, false>);
INSTANTIATE_KERNEL("pyramid_minimum", image_levels, pyramids::Reduction<pyramids::negated, pyramids::negated, true>);
INSTANTIATE_KERNEL("pyramid_maximum", image_levels, pyramids::Reduction<pyramids::unchanged, pyramids::unchanged, true>);
INSTANTIATE_KERNEL("pyramid_mean_depth", image_levels, pyramids::Reduction<pyramids::unchanged, pyramids::unchanged, false>, metal::depth2d<float, metal::access::read>);
INSTANTIATE_KERNEL("pyramid_minimum_depth", image_levels, pyramids::Reduction<pyramids::negated, pyramids::negated, true>, metal::depth2d<float, metal::access::read>);
INSTANTIATE_KERNEL("pyramid_maximum_depth", image_levels, pyramids::Reduction<pyramids::unchanged, pyramids::unchanged, true>, metal::depth2d<float, metal::access::read>);
INSTANTIATE_KERNEL("pyramid_range", image_levels, pyramids::Reduction<pyramids::opposed, pyramids::spanned, true>);
INSTANTIATE_KERNEL("pyramid_log_luminance", image_levels, pyramids::Reduction<pyramids::lit_level, pyramids::mean_level, false>);
