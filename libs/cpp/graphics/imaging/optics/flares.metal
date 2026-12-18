#include <metal_stdlib>

#include "graphics/imaging/optics/flares.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"

#pragma METAL fp math_mode(relaxed)

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr metal::sampler linear_zero(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_zero);

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void flare_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal_table_texture table [[texture(1)]],
    metal::texture2d<float, metal::access::read> visibility [[texture(2)]],
    constant Flare_layer& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float4 seen = visibility.read(uint2(0U));
    const float visible = seen.a > 0.0F ? seen.r : 1.0F;
    const float side = float(metal::min(output.get_width(), output.get_height()));
    const auto spectrum = [&](const Flare_ramp ramp, const float share) { return ramp_sample(table, ramp.first, ramp.count, ramp.offset, share); };
    const float4 flare = visible > 0.0F ? flare_light(parameters, float3(float2(position) + 0.5F, side), spectrum) : float4(float3(0.0F), float(!metal::isnan(anchor_point(parameters.anchor).z)));
    output.write(float4(visible * flare.rgb, flare.a), position);
}

[[kernel]] void flare_occlusion(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> depth [[texture(1)]],
    constant Flare_occlusion& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float3 source = anchor_point(parameters.anchor);
    const float2 pixel = metal::floor(source.xy - parameters.radius) + float2(position);
    const bool reached = metal::fast::distance(pixel + 0.5F, source.xy) <= parameters.radius || metal::all(pixel == metal::floor(source.xy));
    const bool inside = reached && metal::all(pixel >= 0.0F && pixel < float2(texture_extent(depth)));
    const float sample = inside ? depth.read(uint2(pixel)).r : INFINITY;
    const bool clear = inside && !(surface_depth(sample) && sample < source.z);
    output.write(float4(float(clear), 0.0F, 0.0F, float(inside)), position);
}

[[kernel]] void ray_occlusion(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> light [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    constant Ray_occlusion& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float3 source = anchor_point(parameters.anchor);
    const float sample = metal::all(position < texture_extent(depth)) ? depth.read(position).r : INFINITY;
    const bool hidden = surface_depth(sample) && sample < source.z;
    output.write(hidden ? float4(0.0F) : light.read(position), position);
}

[[kernel]] void ray_march(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> light [[texture(1)]],
    metal_table_texture tint [[texture(2)]],
    constant Ray_march& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const auto tap = [&](const float2 at) __attribute__((always_inline)) { return light.sample(linear_zero, at).rgb; };
    const float4 rays = ray_light(parameters, float2(position) + 0.5F, tap);
    output.write(float4(tint.read(uint2(0U)).rgb * rays.rgb, rays.a), position);
}
