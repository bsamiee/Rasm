#include "graphics/shading/primitives.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel, max_total_threads_per_threadgroup(64)]] void image_row_prefix(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant uint& inclusive [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]],
    const uint group [[simdgroup_index_in_threadgroup]]) {
    threadgroup float4 totals[64];
    const float4 value = input.read(position);
    const float4 within = metal::simd_prefix_exclusive_sum(value);
    const float4 total = metal::simd_sum(value);
    if (metal::simd_is_first()) {
        totals[group] = total;
    }
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const auto prior = [&](const auto& self, const uint count, const float4 sum) -> float4 { return count > 0U ? self(self, count - 1U, sum + totals[count - 1U]) : sum; };
    output.write(prior(prior, group, inclusive != 0U ? within + value : within), position);
}

[[kernel]] void image_row_sort(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant uint2& stage [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const uint partner = position.x ^ stage.y;
    const uint width = input.get_width();
    const float4 vacant = float4(-INFINITY, 0.0F, 0.0F, 0.0F);
    const float4 own = position.x < width ? input.read(position) : vacant;
    const float4 other = partner < width ? input.read(uint2(partner, position.y)) : vacant;
    const bool high = ((position.x & stage.x) == 0U) == (position.x < partner);
    const auto key = [](const float4 value) { return metal::select(float4(-INFINITY), value.xwzy, metal::isfinite(value.xwzy)); };
    const float4 left = key(own);
    const float4 right = key(other);
    const float order = metal::dot(float4(8.0F, 4.0F, 2.0F, 1.0F), float4(left > right) - float4(left < right));
    const bool greater = order == 0.0F ? position.x < partner : order > 0.0F;
    output.write(high == greater ? own : other, position);
}

[[kernel]] void image_seed_distance(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> labels [[texture(1)]], const uint2 position [[thread_position_in_grid]]) {
    const float4 nearest = labels.read(position);
    const float2 delta = float2(position) - nearest.xy;
    output.write(float4(nearest.x >= 0.0F ? metal::length(delta) : INFINITY), position);
}

[[kernel]] void image_sum_columns(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> input [[texture(1)]], const uint2 position [[thread_position_in_grid]]) {
    const auto sum = [&](const auto& self, const float4 total, const uint row) -> float4 {
        return row < input.get_height() ? self(self, total + input.read(uint2(position.x, row)), row + 1U) : total;
    };
    output.write(sum(sum, float4(0.0F), 0U), position);
}

[[kernel]] void image_minimum(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant uint& side [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const uint2 origin = position * side;
    const uint2 extent(input.get_width(), input.get_height());
    const uint2 end = metal::min(extent, origin + side);
    const auto reduce = [&](const auto& self, const float minimum, const uint2 at) -> float {
        const uint2 next = at.x + 1U < end.x ? at + uint2(1U, 0U) : uint2(origin.x, at.y + 1U);
        return metal::all(at < end) ? self(self, metal::fmin(minimum, input.read(at).r), next) : minimum;
    };
    output.write(float4(reduce(reduce, INFINITY, origin)), position);
}
