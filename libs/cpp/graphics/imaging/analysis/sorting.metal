#include "graphics/imaging/analysis/sorting.h"
#include "graphics/imaging/grid.h"
#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void spans(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> input [[texture(1)]], constant Spans_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 stored = input.read(position);
    const float3 axis = float3(parameters.axis);
    const float3 weights = float3(parameters.luminance);
    const bool hue = metal::all(axis == float3(1.0F, 0.0F, 0.0F));
    const auto keyed = [&] {
        const auto coordinates = [&] {
            const float3 hsy = to_hsy(unpremultiply_translucent(stored).rgb, weights, parameters.style);
            return metal::dot(axis, metal::select(hsy, float3(0.0F), axis == 0.0F));
        };
        const float key = hue ? hexcone_hue(stored.rgb) : metal::all(axis == float3(0.0F, 0.0F, 1.0F)) ? metal::dot(stored.rgb, weights) / translucency(stored.a) : coordinates();
        const auto jittered = [&] {
            const float draw = unit_draws(int4(0, int(position.y), 0, 0), seeded(parameters.seed)).x;
            return metal::fma(-parameters.jitter, 2.0F * draw - 1.0F, key);
        };
        const float shifted = parameters.jitter > 0.0F ? jittered() : key;
        const float metric = hue ? metal::fract(shifted) : shifted;
        const bool wrapped = parameters.low > parameters.high;
        const bool descending = parameters.descending != 0U;
        const bool2 within = bool2(metric >= parameters.low, metric <= parameters.high);
        const bool member = wrapped ? metal::any(within) : metal::all(within);
        const bool later = wrapped && (within.x == descending);
        return metal::isfinite(metric) ? float4(descending ? -metric : metric, float(member), float(later), 0.0F) : float4(0.0F);
    };
    output.write(stored.a > 0.0F && present(stored) ? keyed() : float4(0.0F), position);
}

[[kernel]] void sort_rows(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> input [[texture(1)]],
    const metal::texture2d<float, metal::access::read> keys [[texture(2)]],
    constant int& channel [[buffer(0)]],
    threadgroup uint2* const row [[threadgroup(0)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint2 dimensions [[threads_per_threadgroup]]) {
    const uint threads = dimensions.x * dimensions.y;
    const uint width = input.get_width();
    constexpr uint word = 8U * sizeof(uint);
    const uint levels = word - metal::clz(metal::max(1U, width - 1U));
    const uint size = 1U << levels;
    const uint mask = size - 1U;
    const uint shift = word + levels;
    const ulong carried = (4UL << shift) - 1UL;
    each(lane, size, threads, [&](const uint x) {
        const float4 value = x < width ? keys.read(uint2(x, group.y)) : float4(0.0F);
        const bool member = x < width && (channel != 0 || value.y != 0.0F);
        const uint phase = uint(channel == 0 && value.z != 0.0F);
        const uint segment = (member ? 0U : (x + 1U) << 2U) | (uint(member) << 1U) | phase;
        const uint rank = ordered_float(channel == 0 ? value.x : value[metal::abs(channel) - 1]);
        row[x] = as_type<uint2>((ulong(segment) << shift) | (ulong(channel < 0 ? ~rank : rank) << levels) | ulong(x));
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(0U, channel == 0 ? levels : 0U, 1U, [&](const uint level) {
        const uint offset = 1U << level;
        each(lane, size / 2U, threads, [&](const uint k) {
            const uint mid = 2U * (k & ~(offset - 1U)) + offset;
            const uint x = mid + (k & (offset - 1U));
            const ulong key = as_type<ulong>(row[x]);
            const ulong prefix = as_type<ulong>(row[mid - 1U]);
            row[x] = as_type<uint2>(metal::max(prefix & ~carried, key & ~carried) | (key & carried));
        });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    });
    each(1U, levels + 1U, 1U, [&](const uint level) {
        each(0U, level, 1U, [&](const uint step) {
            const uint gap = 1U << (level - step - 1U);
            each(lane, size / 2U, threads, [&](const uint k) {
                const uint x = k + (k & ~(gap - 1U));
                const uint2 a = row[x];
                const uint2 b = row[x + gap];
                const bool swap = (as_type<ulong>(a) > as_type<ulong>(b)) == compare_high(x, 1U << level, gap);
                row[x] = swap ? b : a;
                row[x + gap] = swap ? a : b;
            });
            metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        });
    });
    each(lane, width, threads, [&](const uint x) { output.write(input.read(uint2(uint(as_type<ulong>(row[x])) & mask, group.y)), uint2(x, group.y)); });
}

[[kernel]] void normal_scores(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> ranks [[texture(1)]]) {
    const uint2 position = grid_position();
    output.write(normal_quantile_from_tail(ranks.read(position)), position);
}

[[kernel, max_total_threads_per_threadgroup(image_row_sort_threads)]] void image_row_sort(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Row_sort_stage& stage [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]],
    const uint index [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]],
    const uint lanes [[threads_per_simdgroup]]) {
    threadgroup float4 held[2][image_row_sort_threads];
    const auto stored = [&](const uint column) { return column < input.get_width() ? input.read(uint2(column, position.y)) : float4(-INFINITY, 0.0F, 0.0F, 0.0F); };
    const auto key = [](const float4 value) { return metal::select(float4(-INFINITY), value.xwzy, metal::isfinite(value.xwzy)); };
    const auto chosen = [&](const float4 own, const float4 other, const uint block, const uint step) __attribute__((always_inline)) {
        const bool first = (position.x & step) == 0U;
        const float4 left = key(own);
        const float4 right = key(other);
        const float order = metal::dot(float4(8.0F, 4.0F, 2.0F, 1.0F), float4(left > right) - float4(left < right));
        return compare_high(position.x, block, step) == (order == 0.0F ? first : order > 0.0F) ? own : other;
    };

    const struct {
        float4 value;
        uint3 step;
    } initial{stored(position.x), uint3(stage.block, stage.step, 0U)};

    const auto network = [&](const uint, const auto current) {
        const float4 own = current.value;
        const uint3 at = current.step;
        const auto shared = [&]() __attribute__((always_inline)) {
            held[at.z][index] = own;
            metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
            return held[at.z][index ^ at.y];
        };
        const bool crosses_simdgroup = at.y >= lanes;
        const float4 other = crosses_simdgroup ? shared() : metal::simd_shuffle_xor(own, ushort(at.y));
        const float4 kept = chosen(own, other, at.x, at.y);
        const uint3 next = uint3(at.y > 1U ? uint2(at.x, at.y >> 1U) : uint2(at.x << 1U, at.x), at.z ^ uint(crosses_simdgroup));
        return decltype(current){kept, next};
    };
    const auto pending = [&](const auto current) { return current.step.x <= stage.last && current.step.y < size.x; };
    const uint levels = uint(sizeof(uint) * 8U) - metal::clz(size.x - 1U);
    const uint stages = levels * (levels + 1U) / 2U;
    const bool local = stage.step < size.x && metal::popcount(size.x) == 1U;
    output.write(local ? fold(0U, stages, 1U, initial, network, pending).value : chosen(initial.value, stored(position.x ^ stage.step), stage.block, stage.step), position);
}
