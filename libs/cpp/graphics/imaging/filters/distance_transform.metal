#include "distance_transform.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void flood_seeds(
    metal::texture2d<float, metal::access::write> labels [[texture(0)]], metal::texture2d<float, metal::access::read> mask [[texture(1)]], constant Flood_seeds& seeds [[buffer(0)]]) {
    const uint2 position = grid_position();
    const bool4 above = mask.read(position) > seeds.threshold;
    const auto chosen = [&](const uint channels) { return metal::any(above && bool4((uint4(channels) >> uint4(0U, 1U, 2U, 3U)) & 1U)); };
    const bool second = seeds.second != 0U && chosen(seeds.second) != (seeds.complement != 0U);
    labels.write(flood_label(metal::select(int4(-1), int4(position.xyxy), bool2(chosen(seeds.first), second).xxyy)), position);
}

[[kernel]] void jump_flood(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> labels [[texture(1)]], constant Jump_flood& flood [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(flood_label(flooded(labels, position, flood.step)), position);
}

[[kernel]] void flood_distance(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> labels [[texture(1)]]) {
    const uint2 position = grid_position();
    const int4 sites = flood_sites(labels.read(position));
    const bool inside = metal::all(sites.xy == int2(position));
    const int2 opposite = inside ? sites.zw : sites.xy;
    const float distance = metal::length(opposite.x >= 0 ? float2(int2(position) - opposite) : float2(texture_extent(labels)));
    output.write(float4(inside ? float3(-distance, 0.0F, distance) : float3(distance, distance, 0.0F), 1.0F), position);
}
