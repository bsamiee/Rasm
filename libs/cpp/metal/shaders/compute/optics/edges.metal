#include <metal_stdlib>

#include "metal/shaders/compute/optics/filtering.h"

// --- [TYPES] ---------------------------------------------------------------------------

using Read = metal::texture2d<float, metal::access::read>;
using Write = metal::texture2d<float, metal::access::write>;

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void
edge_fold(Write output [[texture(0)]], Read response [[texture(1)]], Read total [[texture(2)]], constant Edge_fold& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float4 each = response.read(position);
    const float4 held = parameters.first != 0 ? float4(0.0F) : total.read(position);
    output.write(parameters.strongest != 0 ? metal::max(held, metal::abs(each)) : held + each * each, position);
}

[[kernel]] void edge_response(Write output [[texture(0)]], Read total [[texture(1)]], constant Edge_response_parameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float3 folded = total.read(position).rgb;
    output.write(float4((parameters.strongest != 0 ? folded : metal::sqrt(folded)) * parameters.gain, 1.0F), position);
}

[[kernel]] void edge_seeds(Write output [[texture(0)]], Read source [[texture(1)]], constant Edge_seeds& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float3 edges = source.read(position).rgb;
    output.write(float4(metal::max3(edges.r, edges.g, edges.b) > parameters.threshold ? 1.0F : 0.0F), position);
}

[[kernel]] void lines(Write output [[texture(0)]],
                      Read distances [[texture(1)]],
                      Read line [[texture(2)]],
                      Read under [[texture(3)]],
                      constant Lines_parameters& parameters [[buffer(0)]],
                      const uint2 position [[thread_position_in_grid]]) {
    const float coverage = metal::clamp(parameters.width / 2.0F - distances.read(position).r, 0.0F, 1.0F);
    const float alpha = metal::max(coverage, parameters.floor);
    output.write(float4(metal::mix(under.read(uint2(0, 0)).rgb, line.read(uint2(0, 0)).rgb, coverage) * alpha, alpha), position);
}
