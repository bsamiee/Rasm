#include <metal_stdlib>

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"
#include "jpeg.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel, required_threads_per_threadgroup(jpeg_limit_tile_width, jpeg_limit_tile_height, 1)]] void imaging_jpeg(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Jpeg_parameters& parameters [[buffer(0)]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint own [[thread_index_in_threadgroup]],
    const uint lane [[thread_index_in_simdgroup]],
    const uint lanes [[threads_per_simdgroup]],
    const uint wave [[simdgroup_index_in_threadgroup]],
    const uint waves [[simdgroups_per_threadgroup]]) {
    threadgroup float4 texels[jpeg::tile_texels];
    threadgroup float samples[jpeg::tile_samples];
    const jpeg::Coding coding(parameters);
    const uint2 position = grid_position();
    const float4 shade = unpremultiply(clamped(input, int2(position)));
    const float4 codes = jpeg::recoded(coding, shade.a > 0.0F ? coding.encoded(shade.rgb) : float4(NAN), texels, samples, local, own, {lane, lanes}, {wave, waves});
    const float3 color = coding.decoded(metal::clamp(codes, 0.0F, jpeg::white));
    metal::all(position < texture_extent(output)) ? output.write(float4(color * shade.a, shade.a), position) : void();
}
