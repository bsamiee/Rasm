#include "graphics/imaging/analysis/sorting.h"
#include "graphics/shading/primitives.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto ranked(const float4 own, const float4 other, const bool first, const bool high) -> float4 {
    const auto key = [](const float4 value) { return metal::select(float4(-INFINITY), value.xwzy, metal::isfinite(value.xwzy)); };
    const float4 left = key(own);
    const float4 right = key(other);
    const float order = metal::dot(float4(8.0F, 4.0F, 2.0F, 1.0F), float4(left > right) - float4(left < right));
    return high == (order == 0.0F ? first : order > 0.0F) ? own : other;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel, max_total_threads_per_threadgroup(64)]] void image_row_prefix(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant uint& inclusive [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]],
    const uint index [[thread_index_in_threadgroup]],
    const uint group [[simdgroup_index_in_threadgroup]],
    const uint lanes [[threads_per_simdgroup]]) {
    threadgroup float4 prefixes[64];
    const float4 value = input.read(position);
    const float4 through = metal::simd_prefix_inclusive_sum(value);
    const float4 within = inclusive != 0U ? through : metal::simd_prefix_exclusive_sum(value);
    prefixes[index] = through;
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const auto prior = [&](const auto& self, const uint count, const float4 sum) -> float4 { return count > 0U ? self(self, count - 1U, sum + prefixes[count * lanes - 1U]) : sum; };
    output.write(prior(prior, group, within), position);
}

[[kernel, max_total_threads_per_threadgroup(256)]] void image_row_sort(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Row_sort_stage& stage [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]],
    const uint index [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    threadgroup float4 held[2][256];
    const auto stored = [&](const uint column) { return column < input.get_width() ? input.read(uint2(column, position.y)) : float4(-INFINITY, 0.0F, 0.0F, 0.0F); };
    const auto chosen = [&](const float4 own, const float4 other, const uint block, const uint step) {
        const bool first = (position.x & step) == 0U;
        return ranked(own, other, first, ((position.x & block) == 0U) == first);
    };
    const auto network = [&](const auto& self, const float4 own, const uint3 at) -> float4 {
        held[at.z][index] = own;
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        const float4 kept = chosen(own, held[at.z][index ^ at.y], at.x, at.y);
        const uint3 next = uint3(at.y > 1U ? uint2(at.x, at.y >> 1U) : uint2(at.x << 1U, at.x), at.z ^ 1U);
        return next.x <= stage.last ? self(self, kept, next) : kept;
    };
    const float4 own = stored(position.x);
    output.write(stage.step < size.x ? network(network, own, uint3(stage.block, stage.step, 0U)) : chosen(own, stored(position.x ^ stage.step), stage.block, stage.step), position);
}

[[kernel]] void image_seed_distance(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> labels [[texture(1)]], const uint2 position [[thread_position_in_grid]]) {
    const float4 nearest = labels.read(position);
    const float2 delta = float2(position) - nearest.xy;
    output.write(float4(nearest.x >= 0.0F ? metal::fast::length(delta) : INFINITY), position);
}

[[kernel]] void image_sum_columns(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> input [[texture(1)]], const uint2 position [[thread_position_in_grid]]) {
    const auto sum = [&](const auto& self, const float4 total, const uint row) -> float4 {
        return row < input.get_height() ? self(self, total + input.read(uint2(position.x, row)), row + 1U) : total;
    };
    output.write(sum(sum, float4(0.0F), 0U), position);
}

[[kernel]] void image_minimum(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> input [[texture(1)]],
    constant uint& quads [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const uint2 origin = 2U * quads * position + 1U;
    const auto reduce = [&](const auto& self, const float minimum, const uint2 tap) -> float {
        const float4 quad = input.gather(edge, float2(origin + 2U * tap));
        const float least = metal::fmin(minimum, metal::fmin(metal::fmin(quad.x, quad.y), metal::fmin(quad.z, quad.w)));
        const uint2 next = metal::select(tap + uint2(1U, 0U), uint2(0U, tap.y + 1U), bool2(tap.x + 1U >= quads));
        return next.y < quads ? self(self, least, next) : least;
    };
    output.write(float4(reduce(reduce, INFINITY, uint2(0U))), position);
}

[[kernel]] void image_first_channel(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> input [[texture(1)]], const uint2 position [[thread_position_in_grid]]) {
    output.write(float4(float3(input.read(position).r), 1.0F), position);
}
