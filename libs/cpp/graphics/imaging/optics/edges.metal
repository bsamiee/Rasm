#include <metal_stdlib>

#include "graphics/imaging/optics/edges.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void edge_fold(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> response [[texture(1)]],
    metal::texture2d<float, metal::access::read> total [[texture(2)]],
    constant Edge_fold& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float4 each = response.read(position);
    const float4 held = parameters.first != 0 ? float4(0.0F) : total.read(position);
    output.write(edge_folded(held, each, parameters.strongest != 0U), position);
}

[[kernel]] void edge_response(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> total [[texture(1)]],
    constant Edge_response_parameters& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float3 folded = total.read(position).rgb;
    output.write(edge_resolved(folded, parameters), position);
}

[[kernel]] void edge_seeds(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    constant Edge_seeds& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float3 edges = source.read(position).rgb;
    output.write(float4(metal::max3(edges.r, edges.g, edges.b) > parameters.threshold ? 1.0F : 0.0F), position);
}

[[kernel]] void lines(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> distances [[texture(1)]],
    metal::texture2d<float, metal::access::read> line [[texture(2)]],
    metal::texture2d<float, metal::access::read> under [[texture(3)]],
    constant Lines_parameters& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float coverage = metal::saturate(parameters.width / 2.0F - distances.read(position).r);
    const float alpha = metal::max(coverage, parameters.floor);
    output.write(float4(metal::mix(under.read(uint2(0, 0)).rgb, line.read(uint2(0, 0)).rgb, coverage) * alpha, alpha), position);
}
