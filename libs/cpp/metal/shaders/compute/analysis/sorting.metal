#include "metal/shaders/compute/analysis/sorting.h"
#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/shader_types.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void spans(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                      metal::texture2d<float, metal::access::read> input [[texture(1)]],
                      constant Spans_parameters& parameters [[buffer(0)]],
                      const uint2 position [[thread_position_in_grid]]) {
    const float4 stored = input.read(position);
    if (!(stored.a > 0.0F)) {
        output.write(float4(0.0F), position);
        return;
    }
    const float3 straight = unassociated(stored).rgb;
    const float3 axis = float3(parameters.axis);
    const float3 weights = float3(parameters.luminance);
    float metric;
    if (metal::all(axis == float3(0.0F, 0.0F, 1.0F))) {
        metric = metal::dot(straight, weights);
    } else {
        const float3 hsy = to_hsy(straight, weights, parameters.style);
        metric = metal::dot(axis, metal::select(hsy, float3(0.0F), axis == 0.0F));
    }
    const bool wrapped = parameters.low > parameters.high;
    const bool descending = parameters.descending != 0U;
    const bool upper = metric >= parameters.low;
    const bool lower = metric <= parameters.high;
    const bool member = wrapped ? upper || lower : upper && lower;
    const bool later = wrapped && ((metric < parameters.low) != descending);
    output.write(float4(descending ? -metric : metric, float(member), float(later), 0.0F), position);
}

[[kernel]] void normal_scores(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                              metal::texture2d<float, metal::access::read> ranks [[texture(1)]],
                              const uint2 position [[thread_position_in_grid]]) {
    const float4 tails = ranks.read(position);
    output.write(float4(normal_quantile_from_tail(tails.x), normal_quantile_from_tail(tails.y), normal_quantile_from_tail(tails.z), normal_quantile_from_tail(tails.w)), position);
}
