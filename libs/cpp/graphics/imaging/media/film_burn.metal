#include <metal_stdlib>

#include "graphics/imaging/media/film_burn.h"
#include "graphics/shading/grid.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void film_burn(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::sample> picture [[texture(1)]], constant Film_burn& burn [[buffer(0)]]) {
    constexpr metal::sampler linear(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);
    const uint2 at = grid_position();
    output.write(burned([&](const float2 place) { return picture.sample(linear, place); }, at, burn), at);
}
