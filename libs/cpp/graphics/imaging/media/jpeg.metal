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
    const uint2 tile(jpeg_limit_tile_width, jpeg_limit_tile_height);
    const jpeg::Coding coding(parameters);
    const uint2 position = grid_position();
    const uint2 inside = local % jpeg::side;
    const uint place = inside.y * jpeg::side + inside.x;
    const auto at = [&](const threadgroup float4* const held) { return [=](const uint2 sample) { return held[sample.y * tile.x + sample.x]; }; };
    const auto block = [&](const threadgroup float4* const held) { return [=](const uint index) { return held[own - place + index % jpeg::side + index / jpeg::side * (tile.x) - inside.y * (tile.x - jpeg::side)]; }; };
    const auto stage = [&](threadgroup float4* const held, const float4 value) {
        held[own] = value;
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    };
    const float4 shade = unpremultiply(clamped(input, int2(position)));
    stage(planes, shade.a > 0.0F ? coding.encoded(shade.rgb) : float4(jpeg::missing));
    stage(spectra, float4(planes[own].x, metal::all(local << coding.shift < tile) ? coding.pooled(local, at(planes)) : float3(0.0F)));
    stage(planes, coding.mended(place, block(spectra)));
    stage(spectra, coding.transformed<1U, true>(place, block(planes)));
    stage(planes, coding.quantized(place, coding.transformed<jpeg::side, true>(place, block(spectra))));
    stage(spectra, coding.transformed<jpeg::side, false>(place, block(planes)));
    stage(planes, metal::clamp(coding.transformed<1U, false>(place, block(spectra)) + jpeg::level, 0.0F, jpeg::white));
    const float3 color = coding.decoded(float4(planes[own].x, at(planes)(local >> coding.shift).yzw));
    metal::all(position < texture_extent(output)) ? output.write(float4(color * shade.a, shade.a), position) : void();
}
