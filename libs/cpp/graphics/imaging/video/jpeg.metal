#include <metal_stdlib>

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"
#include "jpeg.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel, required_threads_per_threadgroup(jpeg_limit_tile_width, jpeg_limit_tile_height, 1)]] void imaging_jpeg_generation(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant imaging_jpeg_save& save [[buffer(0)]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint own [[thread_index_in_threadgroup]],
    const uint lane [[thread_index_in_simdgroup]],
    const uint lanes [[threads_per_simdgroup]],
    const uint wave [[simdgroup_index_in_threadgroup]],
    const uint waves [[simdgroups_per_threadgroup]]) {
    threadgroup float4 texels[jpeg::tile_texels];
    threadgroup float samples[jpeg::tile_samples];
    const jpeg::Coding coding(save.coding);
    const int2 position = int2(grid_position()) - int2(int(imaging_jpeg_lead(save.left, jpeg_limit_tile_width)), int(imaging_jpeg_lead(save.top, jpeg_limit_tile_height)));
    const float4 shade = unpremultiply(clamped(input, position));
    const float4 codes = jpeg::recoded(coding, shade.a > 0.0F ? coding.encoded(shade.rgb) : float4(NAN), texels, samples, local, own, {lane, lanes}, {wave, waves});
    const float3 color = coding.decoded(metal::clamp(codes, 0.0F, jpeg::white));
    metal::all(position >= 0 && position < int2(texture_extent(output))) ? output.write(float4(color * shade.a, shade.a), uint2(position)) : void();
}
