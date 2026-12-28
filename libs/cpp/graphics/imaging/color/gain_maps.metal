#include "gain_maps.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler picture_uv(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void gain_encode(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> standard [[texture(1)]],
    const metal::texture2d<float> alternate [[texture(2)]],
    const constant Gain_encode& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const float2 uv = shading::sample_position(pixel) / float2(texture_extent(output));
    output.write(gain_encoded(standard.sample(picture_uv, uv), alternate.sample(picture_uv, uv), settings), pixel);
}

[[kernel]] void gain_decode(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> standard [[texture(1)]],
    const metal::texture2d<float> gain [[texture(2)]],
    const constant Gain_decode& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const float2 uv = shading::sample_position(pixel) / float2(texture_extent(output));
    output.write(gain_decoded(standard.sample(picture_uv, uv), gain.sample(picture_uv, uv), settings), pixel);
}
