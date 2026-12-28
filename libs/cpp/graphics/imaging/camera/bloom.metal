#include <metal_stdlib>

#include "bloom.h"
#include "graphics/imaging/filters/downsampling.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

// --- [VALUES] --------------------------------------------------------------------------

namespace {

constexpr metal::sampler linear_clamp(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [HIGHLIGHTS]

[[stitchable]] auto bright_pass(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 { return float4(parameters_of<Bright_pass_parameters>(step)(color), 0.0F); }

// --- [PYRAMID]

[[kernel]] void bloom_downsample(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::sample> finer [[texture(1)]], constant Bloom_downsample& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 scale = float2(texture_extent(finer)) / float2(texture_extent(output));
    const bool2 reduced = scale != 1.0F;
    const auto tap = [&](const float2 at, const float weight) { return weight * metal::float2x4(finer.sample(linear_clamp, at), float4(1.0F)); };
    const auto response = [&](const float4 color) { return record.weighted != 0U ? 1.0F / (1.0F + metal::max(0.0F, metal::max3(color.r, color.g, color.b))) : 1.0F; };
    const auto averaged = [&] { return restrained_mean(tap, (float2(position) + 0.5F) * scale, metal::select(float2(0.0F), 0.5F * scale, reduced), response); };
    output.write(metal::any(reduced) ? averaged() : finer.read(position), position);
}

[[kernel]] void bloom_merge(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> fine [[texture(1)]],
    metal::texture2d<float, metal::access::sample> coarse [[texture(2)]],
    constant Bloom_merge& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 scale = float2(texture_extent(coarse)) / float2(texture_extent(output));
    const float4 kept = record.weight < 1.0F ? fine.read(position) : float4(0.0F);
    const auto spread = [&] { return float4(float3(record.tint), 1.0F) * cubic_bspline(coarse, (float2(position) + 0.5F) * scale, scale != 1.0F); };
    output.write(record.weight > 0.0F ? metal::mix(kept, spread(), record.weight) : kept, position);
}
