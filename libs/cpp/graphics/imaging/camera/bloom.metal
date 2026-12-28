#include <metal_stdlib>

#include "bloom.h"
#include "graphics/imaging/filters/downsampling.h"
#include "graphics/shading/color/spaces.h"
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

[[kernel]] void glare_source(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> coverage [[texture(2)]],
    constant Glare_source& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Glare_source record = parameters;
    const float share = metal::is_null_texture(coverage) ? 1.0F : coverage.read(position).r;
    const float3 light = share > 0.0F ? share * record.bright(display_decoded(picture.read(position), record.encoding)) : float3(0.0F);
    output.write(float4(light, record.opacity * metal::saturate(metal::max3(light.r, light.g, light.b))), position);
}

[[kernel]] void glare_join(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> spread [[texture(2)]],
    metal::texture2d<float, metal::access::read> source [[texture(3)]],
    metal::texture2d<float, metal::access::read> green [[texture(4)]],
    metal::texture2d<float, metal::access::read> blue [[texture(5)]],
    constant Glare_join& parameters [[buffer(0)]],
    constant float4& tint [[buffer(1)]]) {
    const uint2 position = grid_position();
    const Glare_join record = parameters;
    const float4 light = spread.read(position);
    const float4 layered(light.r, metal::is_null_texture(green) ? light.g : green.read(position).g, metal::is_null_texture(blue) ? light.b : blue.read(position).b, light.a);
    const float3 emitted = record.core > 0.0F ? source.read(position).rgb : float3(0.0F);
    output.write(display_encoded(record(display_decoded(picture.read(position), record.source), layered, emitted, tint), record.destination), position);
}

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
