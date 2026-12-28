#include <metal_stdlib>

#include "glare.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"

// --- [VALUES] --------------------------------------------------------------------------

namespace {

constexpr metal::sampler stretched(metal::coord::normalized, metal::filter::linear, metal::address::clamp_to_edge);

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto lane_share(const float3 shares) -> float4 { return float4(shares, rec709_luma(shares)); }

inline auto distance_at(const metal::texture2d<float, metal::access::read> distances, const uint2 position) -> float {
    const float distance = distances.read(position).r;
    return surface_depth(distance) ? distance : depth_background_limit;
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
    const float share = read_or(coverage, position, float4(1.0F)).r;
    const float3 light = share > 0.0F ? metal::min(share * glare.light(display_decoded_premultiplied(picture.read(position), glare.source)), float(HALF_MAX)) : float3(0.0F);
    const bool placed = !metal::is_null_texture(distances);
    const float3 scattered = placed ? light * glare.scattered(distance_at(distances, position)) : light;
    output.write(float4(scattered, placed ? rec709_luma(light) : glare.opacity * metal::saturate(metal::max3(light.r, light.g, light.b))), position);
}

[[kernel]] void imaging_glare_gather(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> finer [[texture(1)]],
    metal::texture2d<float, metal::access::sample> wider [[texture(2)]],
    constant imaging_glare& parameters [[buffer(0)]],
    constant imaging_glare_level& level [[buffer(1)]]) {
    const uint2 position = grid_position();
    const imaging_glare glare = parameters;
    const float texel = level.texel;
    const float2 scale = float2(texture_extent(wider)) / float2(texture_extent(output));
    const float4 beyond = cubic_bspline(wider, (float2(position) + 0.5F) * scale, scale != 1.0F);
    const float4 gathered = level.widest != 0U ? lane_share(imaging_glare_moved(glare, 2.0F * texel, true)) * beyond : beyond;
    output.write(texel > 1.0F ? metal::fma(lane_share(imaging_glare_moved(glare, texel, false)), finer.read(position), gathered) : gathered, position);
}

[[kernel]] void imaging_glare_join(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> spread [[texture(2)]],
    metal::texture2d<float, metal::access::read> source [[texture(3)]],
    metal::texture2d<float, metal::access::read> distances [[texture(4)]],
    metal::texture2d<float, metal::access::sample> dirt [[texture(5)]],
    constant imaging_glare& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const imaging_glare glare = parameters;
    const float4 light = spread.read(position);
    const bool placed = !metal::is_null_texture(distances);
    const auto before = [&] {
        const float3 scattered = glare.scattered(distance_at(distances, position));
        return metal::saturate(safe_div(rec709_luma(scattered) * light.a, rec709_luma(light.rgb), 1.0F));
    };
    const auto soiled = [&] { return 1.0F + glare.dirt * dirt.sample(stretched, (float2(position) + 0.5F) / float2(texture_extent(picture))).r; };
    const float share = (placed ? before() : 1.0F) * (metal::is_null_texture(dirt) ? 1.0F : soiled());
    const float3 moved = metal::is_null_texture(source) ? float3(0.0F) : imaging_glare_taken(glare) * source.read(position).rgb;
    const float4 joined = imaging_glare_joined(glare, display_decoded_premultiplied(picture.read(position), glare.source), share * light.rgb, moved, placed ? 0.0F : light.a);
    output.write(display_encoded_premultiplied(joined, glare.destination), position);
}
