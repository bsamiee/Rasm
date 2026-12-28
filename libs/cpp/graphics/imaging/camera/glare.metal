#include <metal_stdlib>

#include "glare.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto distance_at(const metal::texture2d<float, metal::access::read> distances, const uint2 position) -> float {
    return metal::is_null_texture(distances) ? -1.0F : metal::max(distances.read(position).r, 0.0F);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_glare_source(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> coverage [[texture(2)]],
    metal::texture2d<float, metal::access::read> distances [[texture(3)]],
    constant imaging_glare& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const imaging_glare glare = parameters;
    output.write(glare.sent(display_decoded(picture.read(position), glare.stored), read_or(coverage, position, float4(1.0F)).r, distance_at(distances, position)), position);
}

[[kernel]] void imaging_glare_gather(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> finer [[texture(1)]],
    metal::texture2d<float, metal::access::sample> wider [[texture(2)]],
    constant imaging_glare& parameters [[buffer(0)]],
    constant imaging_glare_level& level [[buffer(1)]]) {
    const uint2 position = grid_position();
    const imaging_glare glare = parameters;
    const float texel = level.texel;
    const float2 scale = float2(texture_extent(wider)) / float2(level.whole);
    const float4 beyond = cubic_bspline(wider, (float2(level.origin) + graphics::shading::sample_position(position)) * scale, scale != 1.0F);
    const float4 gathered = level.widest != 0U ? lane_share(imaging_glare_moved(glare, 2.0F * texel, true)) * beyond : beyond;
    output.write(level.joins != 0U ? metal::fma(lane_share(imaging_glare_moved(glare, texel, false)), finer.read(position), gathered) : gathered, position);
}

[[kernel]] void imaging_glare_join(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> spread [[texture(2)]],
    metal::texture2d<float, metal::access::read> source [[texture(3)]],
    metal::texture2d<float, metal::access::read> distances [[texture(4)]],
    metal::texture2d<float, metal::access::sample> dirt [[texture(5)]],
    constant imaging_glare& parameters [[buffer(0)]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::filter::linear, metal::address::clamp_to_edge);
    const uint2 position = grid_position();
    const imaging_glare glare = parameters;
    const float soil = metal::is_null_texture(dirt) ? 0.0F : dirt.sample(linear, graphics::shading::sample_position(position) / float2(texture_extent(picture))).r;
    const float3 moved = metal::is_null_texture(source) ? float3(0.0F) : imaging_glare_taken(glare) * source.read(position).rgb;
    const float4 joined = glare.joined(display_decoded(picture.read(position), glare.stored), read_or(spread, position, float4(0.0F)), moved, distance_at(distances, position), soil);
    output.write(display_encoded(joined, glare.destination), position);
}
