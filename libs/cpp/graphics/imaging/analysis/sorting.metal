#include "graphics/imaging/analysis/sorting.h"
#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/primitives.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void spans(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Spans_parameters& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float4 stored = input.read(position);
    const float3 axis = float3(parameters.axis);
    const float3 weights = float3(parameters.luminance);
    const auto keyed = [&] {
        const float3 straight = unpremultiply_translucent(stored).rgb;
        const float key =
            metal::all(axis == float3(0.0F, 0.0F, 1.0F)) ? metal::dot(straight, weights) : metal::dot(axis, metal::select(to_hsy(straight, weights, parameters.style), float3(0.0F), axis == 0.0F));
        const auto shifted = [&] {
            const float draw = unit_draws(int4(0, int(position.y), 0, 0), seeded(parameters.seed)).x;
            const float member = key - parameters.jitter * (2.0F * draw - 1.0F);
            return axis.x != 0.0F ? metal::fract(member) : member;
        };
        const float metric = parameters.jitter > 0.0F ? shifted() : key;
        const bool wrapped = parameters.low > parameters.high;
        const bool descending = parameters.descending != 0U;
        const bool2 within = bool2(metric >= parameters.low, metric <= parameters.high);
        const bool member = wrapped ? metal::any(within) : metal::all(within);
        const bool later = wrapped && (within.x == descending);
        return float4(descending ? -metric : metric, float(member), float(later), 0.0F);
    };
    output.write(stored.a > 0.0F ? keyed() : float4(0.0F), position);
}

[[kernel]] void normal_scores(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> ranks [[texture(1)]], const uint2 position [[thread_position_in_grid]]) {
    const float4 tails = ranks.read(position);
    const auto ranked = [&](const auto... channel) { return float4(normal_quantile_from_tail(tails[channel])...); };
    output.write(ranked(0U, 1U, 2U, 3U), position);
}
