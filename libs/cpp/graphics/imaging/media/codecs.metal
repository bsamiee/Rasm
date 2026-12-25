#include <metal_stdlib>

#include "graphics/imaging/media/codecs.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/sampling.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void codec_vectors(metal::texture2d<float, metal::access::write> vectors [[texture(0)]], metal::texture2d<float, metal::access::read> flow [[texture(1)]]) {
    constexpr float quarters = 4.0F;
    const uint2 at = grid_position();
    const float2 motion = area_average(flow, shading::sample_position(at) * float(codec_limit_block), float2(codec_limit_block)).xy;
    vectors.write(float4(metal::rint(quarters * motion) / quarters, 0.0F, 0.0F), at);
}

[[kernel, required_threads_per_threadgroup(jpeg_limit_tile_width, jpeg_limit_tile_height, 1)]] void codec_prediction(metal::texture2d<float, metal::access::write> shown [[texture(0)]],
    metal::texture2d<float, metal::access::read> now [[texture(1)]],
    metal::texture2d<float, metal::access::read> before [[texture(2)]],
    metal::texture2d<float, metal::access::read> vectors [[texture(3)]],
    constant Codec_prediction& parameters [[buffer(0)]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint own [[thread_index_in_threadgroup]]) {
    threadgroup float4 planes[jpeg_limit_tile_width * jpeg_limit_tile_height];
    threadgroup float4 spectra[jpeg_limit_tile_width * jpeg_limit_tile_height];
    constexpr Texture_filter cubic{metal_sampling_code_cubic, 2, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp};
    const Codec_prediction record = parameters;
    const uint2 position = grid_position();
    const uint2 extent = texture_extent(shown);
    const uint2 block = position / uint(codec_limit_block);
    const auto broken = record.broken(block.y * ((extent.x + codec_limit_block - 1U) / codec_limit_block) + block.x);
    const bool whole = metal::is_null_texture(before) || (record.whole() && !broken(record.damage.keys, 0U));
    const auto moved = [&] {
        const bool still = metal::is_null_texture(vectors) || broken(record.damage.vectors, 1U);
        const float2 vector = still ? float2(0.0F) : (1.0F + record.overshoot) * vectors.read(metal::min(block, texture_extent(vectors) - 1U)).xy;
        return sampled(before, shading::sample_position(position) + vector, cubic);
    };
    const float4 guess = whole ? float4(0.0F) : moved();
    const float4 change = clamped(now, int2(position)) - guess;
    const jpeg::Coding coding(record.correction);
    const float4 codes = jpeg::Tile{planes, spectra, local, own}.recoded(coding, float4(jpeg::white * jpeg::split(change.rgb), 0.0F) + jpeg::level) - jpeg::level;
    const float3 kept = whole ? float3(1.0F) : 1.0F - float3(broken(record.damage.luma, 2U), float2(broken(record.damage.chroma, 3U)));
    const float3 color = metal::rint(metal::clamp(jpeg::white * guess.rgb + jpeg::joined(kept * codes.xyz), 0.0F, jpeg::white)) / jpeg::white;
    metal::all(position < extent) ? shown.write(float4(color, metal::saturate(guess.a + kept.x * change.a)), position) : void();
}
