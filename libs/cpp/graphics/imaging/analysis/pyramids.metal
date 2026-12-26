#include <metal_stdlib>

#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/instantiation.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [PYRAMID_REDUCTIONS]

INSTANTIATE_KERNEL("pyramid_mean", image_levels, pyramids::Reduction<pyramids::unchanged, pyramids::unchanged, false>);
INSTANTIATE_KERNEL("pyramid_minimum", image_levels, pyramids::Reduction<pyramids::negated, pyramids::negated, true>);
INSTANTIATE_KERNEL("pyramid_maximum", image_levels, pyramids::Reduction<pyramids::unchanged, pyramids::unchanged, true>);
INSTANTIATE_KERNEL("pyramid_mean_depth", image_levels, pyramids::Reduction<pyramids::unchanged, pyramids::unchanged, false>, metal::depth2d<float, metal::access::read>);
INSTANTIATE_KERNEL("pyramid_minimum_depth", image_levels, pyramids::Reduction<pyramids::negated, pyramids::negated, true>, metal::depth2d<float, metal::access::read>);
INSTANTIATE_KERNEL("pyramid_maximum_depth", image_levels, pyramids::Reduction<pyramids::unchanged, pyramids::unchanged, true>, metal::depth2d<float, metal::access::read>);
INSTANTIATE_KERNEL("pyramid_range", image_levels, pyramids::Reduction<pyramids::opposed, pyramids::spanned, true>);
INSTANTIATE_KERNEL("pyramid_log_luminance", image_levels, pyramids::Reduction<pyramids::lit_level, pyramids::mean_level, false>);

// --- [MIP_REDUCTION]

[[kernel]] void pyramid_minimum_level(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> input [[texture(1)]]) {
    const uint2 position = grid_position();
    const auto negated_texel = [&](const uint2 at) { return -input.read(at); };
    const auto row = pyramids::row_of<pyramids::Reduction<pyramids::negated, pyramids::negated, true>>(negated_texel);
    output.write(-pyramids::reduced<pyramids::Reduction<pyramids::negated, pyramids::negated, true>>(position, texture_extent(input), row), position);
}
