#include <metal_stdlib>

#include "graphics/imaging/media/jpeg.h"
#include "graphics/shading/color.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/sampling.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel, required_threads_per_threadgroup(jpeg_limit_tile_width, jpeg_limit_tile_height, 1)]] void jpeg_generation(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Jpeg_parameters& parameters [[buffer(0)]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint own [[thread_index_in_threadgroup]]) {
    threadgroup float4 planes[jpeg_limit_tile_width * jpeg_limit_tile_height];
    threadgroup float4 spectra[jpeg_limit_tile_width * jpeg_limit_tile_height];
    const jpeg::Coding coding(parameters);
    const uint2 position = grid_position();
    const float4 shade = unpremultiply(clamped(input, int2(position)));
    const float4 codes = jpeg::Tile{planes, spectra, local, own}.recoded(coding, shade.a > 0.0F ? coding.encoded(shade.rgb) : float4(NAN));
    const float3 color = coding.decoded(metal::clamp(codes, 0.0F, jpeg::white));
    metal::all(position < texture_extent(output)) ? output.write(float4(color * shade.a, shade.a), position) : void();
}
