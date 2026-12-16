#include <metal_stdlib>

#include "graphics/imaging/optics/edges.h"
#include "graphics/shading/sampling.h"
#include "graphics/shading/varying.h"

#pragma METAL fp math_mode(relaxed)

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void edge_fold(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> response [[texture(1)]],
    metal::texture2d<float, metal::access::read> total [[texture(2)]],
    constant Edge_fold& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    output.write(edge_folded(parameters.first != 0U ? float4(0.0F) : total.read(position), response.read(position), parameters), position);
}

[[kernel]] void edge_response(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> total [[texture(1)]],
    constant Edge_response_parameters& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    output.write(edge_resolved(total.read(position).rgb, parameters), position);
}

[[kernel]] void edge_seeds(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    constant Edge_seeds& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float3 edges = source.read(position).rgb;
    output.write(float4(metal::max3(edges.r, edges.g, edges.b) > parameters.threshold), position);
}

[[kernel]] void lines(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> distances [[texture(1)]],
    metal::texture2d<float, metal::access::read> line [[texture(2)]],
    metal::texture2d<float, metal::access::read> under [[texture(3)]],
    constant Lines_parameters& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float2 uv = (float2(position) + 0.5F) / float2(texture_extent(output));
    const float radius = 0.5F * varied(parameters.width, uv);
    const float coverage = radius > 0.0F ? metal::saturate(radius - distances.read(position).r) : 0.0F;
    const float alpha = metal::max(coverage, parameters.floor);
    const float3 ink = metal::mix(under.read(uint2(0U)).rgb, line.read(uint2(0U)).rgb, coverage);
    output.write(float4(ink * alpha, alpha), position);
}
