#include <metal_stdlib>

#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/shading/instantiation.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_KERNEL("pyramid_mean", image_levels, pyramids::Mean);
INSTANTIATE_KERNEL("pyramid_minimum", image_levels, pyramids::Minimum);
INSTANTIATE_KERNEL("pyramid_maximum", image_levels, pyramids::Maximum);
INSTANTIATE_KERNEL("pyramid_range", image_levels, pyramids::Range);
INSTANTIATE_KERNEL("pyramid_log_luminance", image_levels, pyramids::Log_luminance);
