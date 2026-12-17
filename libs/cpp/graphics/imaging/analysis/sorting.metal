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

[[kernel]] void sort_rows(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> input [[texture(1)]],
    const metal::texture2d<float, metal::access::read> keys [[texture(2)]],
    constant int& channel [[buffer(0)]],
    threadgroup uint2* const row [[threadgroup(0)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint2 dimensions [[threads_per_threadgroup]]) {
    const uint threads = dimensions.x;
    const uint width = input.get_width();
    const uint levels = 32U - metal::clz(metal::max(1U, width - 1U));
    const uint size = 1U << levels;
    const uint mask = size - 1U;
    const auto load = [&](const uint x) {
        const float4 value = keys.read(uint2(x, group.y));
        const auto keyed = [&] {
            const float key = value[metal::abs(channel) - 1];
            return float4(channel < 0 ? -key : key, 1.0F, 0.0F, 0.0F);
        };
        return channel == 0 ? value : keyed();
    };
    each(lane, size, threads, [&](const uint x) {
        const float4 key = x < width ? load(x) : float4(0.0F);
        const bool start = x >= width || (channel == 0 && (x == 0U || key.y == 0.0F || load(x - 1U).y == 0.0F));
        const uint bits = key.x == 0.0F ? 0U : as_type<uint>(key.x);
        row[x] = uint2(start ? x : 0U, bits ^ (key.x < 0.0F ? ~0U : 1U << 31U));
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(0U, channel == 0 ? levels : 0U, 1U, [&](const uint level) {
        const uint offset = 1U << level;
        each(lane, size / 2U, threads, [&](const uint k) {
            const uint mid = 2U * (k & ~(offset - 1U)) + offset;
            const uint x = mid + (k & (offset - 1U));
            row[x].x = metal::max(row[mid - 1U].x, row[x].x);
        });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    });
    each(lane, size, threads, [&](const uint x) {
        const uint phase = channel == 0 && x < width ? uint(load(x).z) : 0U;
        row[x].x = ((2U * row[x].x + phase) << levels) | x;
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(1U, levels + 1U, 1U, [&](const uint level) {
        each(0U, level, 1U, [&](const uint step) {
            const uint gap = 1U << (level - step - 1U);
            each(lane, size / 2U, threads, [&](const uint k) {
                const uint x = k + (k & ~(gap - 1U));
                const uint2 a = row[x];
                const uint2 b = row[x + gap];
                const bool different = ((a.x ^ b.x) & ~mask) != 0U;
                const bool greater = different || a.y == b.y ? a.x > b.x : a.y > b.y;
                const bool swap = greater != ((x & (1U << level)) != 0U);
                row[x] = swap ? b : a;
                row[x + gap] = swap ? a : b;
            });
            metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        });
    });
    each(lane, width, threads, [&](const uint x) { output.write(input.read(uint2(row[x].x & mask, group.y)), uint2(x, group.y)); });
}

[[kernel]] void normal_scores(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> ranks [[texture(1)]], const uint2 position [[thread_position_in_grid]]) {
    const float4 tails = ranks.read(position);
    const auto ranked = [&](const auto... channel) { return float4(normal_quantile_from_tail(tails[channel])...); };
    output.write(ranked(0U, 1U, 2U, 3U), position);
}
