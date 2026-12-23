#include <metal_stdlib>

#include "graphics/imaging/grid.h"
#include "graphics/imaging/optics/tone.h"
#include "graphics/shading/sampling.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler linear_clamp(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);
constexpr constant uint tone_splat_threads = 256U;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void tone_stops(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> levels [[texture(2)]],
    metal::texture2d<float, metal::access::read> range [[texture(3)]],
    constant Tone_stops& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float raw_level = levels.read(position).r;
    const float level = metal::isfinite(raw_level) ? raw_level : 0.0F;
    const float stop = parameters.density > 0.0F ? metal::clamp((level - range.read(uint2(0U)).r) * parameters.density, 0.0F, float(parameters.slices - 1)) : 0.0F;
    const float weight = metal::isfinite(raw_level) ? metal::max(source.read(position).a, 0.0F) : 0.0F;
    output.write(float4(level, weight, stop, 0.0F), position);
}

[[kernel, max_total_threads_per_threadgroup(tone_splat_threads)]] void tone_splat(metal::texture2d_array<float, metal::access::write> slabs [[texture(0)]],
    metal::texture2d<float, metal::access::write> cells [[texture(1)]],
    metal::texture2d<float, metal::access::read> stops [[texture(2)]],
    constant Tone_splat& parameters [[buffer(0)]],
    const uint2 cell [[threadgroup_position_in_grid]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 group [[threads_per_threadgroup]],
    const uint wave [[simdgroup_index_in_threadgroup]],
    const uint waves [[simdgroups_per_threadgroup]]) {
    constexpr uint banks = tone_splat_threads / 32U;
    threadgroup metal::atomic_float bins[banks][tone_max_slices * 2U];
    threadgroup float2 totals[tone_max_slices / 2U];
    const uint used = metal::min(waves, banks);
    threadgroup metal::atomic_float* const sums = bins[wave % used];
    const uint pairs = metal::min(uint(parameters.slices) / 2U, metal::min(slabs.get_array_size(), tone_max_slices / 2U));
    const uint slices = pairs * 2U;
    const uint lane = local.y * group.x + local.x;
    const uint lanes = group.x * group.y;
    each(lane, 2U * slices * used, lanes, [&](const uint slot) { metal::atomic_store_explicit(&bins[slot % used][slot / used], 0.0F, metal::memory_order_relaxed); });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const uint pitch = uint(parameters.pitch);
    const uint2 start = cell * pitch;
    const uint2 limit = metal::min(start + pitch, texture_extent(stops));
    each(start.y + local.y, limit.y, group.y, [&](const uint y) {
        each(start.x + local.x, limit.x, group.x, [&](const uint x) {
            const float4 placed = stops.read(uint2(x, y));
            const uint low = metal::min(uint(placed.z), slices - 2U);
            const float above = placed.y * metal::saturate(placed.z - float(low));
            const auto deposit = [&](const uint slice, const float contribution) {
                each(0U, uint(contribution > 0.0F), 1U, [&](const uint) {
                    metal::atomic_fetch_add_explicit(&sums[2U * slice], placed.x * contribution, metal::memory_order_relaxed);
                    metal::atomic_fetch_add_explicit(&sums[2U * slice + 1U], contribution, metal::memory_order_relaxed);
                });
            };
            deposit(low, placed.y - above);
            deposit(low + 1U, above);
        });
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(lane, pairs, lanes, [&](const uint pair) {
        const float4 group_sum = fold(0U, used, 1U, float4(0.0F), [&](const uint index, const float4 sum) {
            const auto channel = [&](const uint offset) { return metal::atomic_load_explicit(&bins[index][4U * pair + offset], metal::memory_order_relaxed); };
            return sum + float4(channel(0U), channel(1U), channel(2U), channel(3U));
        });
        totals[pair] = group_sum.xy + group_sum.zw;
        slabs.write(group_sum, cell, pair);
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(0U, uint(lane == 0U), 1U, [&](const uint) {
        const float2 total = fold(0U, pairs, 1U, float2(0.0F), [&](const uint pair, const float2 sum) { return sum + totals[pair]; });
        cells.write(float4(total, 0.0F, 0.0F), cell);
    });
}

[[kernel]] void tone_blur(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::read> input [[texture(1)]],
    constant Tone_blur& parameters [[buffer(0)]],
    const device float* weights [[buffer(2)]],
    const uint2 cell [[threadgroup_position_in_grid]],
    const uint slice [[thread_index_in_threadgroup]]) {
    const uint pairs = output.get_array_size();
    each(0U, uint(slice < pairs), 1U, [&](const uint) {
        const uint direction = uint(parameters.vertical != 0U);
        const int origin = -int(parameters.taps / 2U);
        const int2 axis(1 - int(direction), int(direction));
        const int along = int(cell[direction]);
        const uint first = uint(metal::max(0, -along - origin));
        const uint last = metal::min(parameters.taps, uint(int(texture_extent(input)[direction]) - along - origin));
        const auto tap = [&](const uint index, const float4 sum) {
            const int2 at = int2(cell) + (origin + int(index)) * axis;
            return metal::fma(input.read(uint2(at), slice), float4(weights[index]), sum);
        };
        output.write(parameters.taps != 0U ? fold(first, last, 1U, float4(0.0F), tap) : input.read(cell, slice), cell, slice);
    });
}

[[kernel]] void local_tone(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> stops [[texture(2)]],
    metal::texture2d_array<float, metal::access::sample> slabs [[texture(3)]],
    metal::texture2d<float, metal::access::sample> cells [[texture(4)]],
    constant Local_tone_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 color = source.read(position);
    const auto gain = [&] {
        const float4 placed = stops.read(position);
        const float2 pixel = (float2(position) + 0.5F) * parameters.scale;
        const float2 prior_center = float2(texture_extent(cells)) - 1.5F;
        const float2 last_center = 0.5F * (prior_center + 0.5F + float2(texture_extent(source)) * parameters.scale);
        const float2 end = prior_center + (pixel - prior_center) / (last_center - prior_center);
        const float2 at = metal::select(pixel, end, prior_center >= 0.0F && pixel > prior_center);
        const auto broad = [&] {
            const float2 smooth = cells.sample(linear_clamp, at).xy;
            return smooth.y > 0.0F ? smooth.x / smooth.y : placed.x;
        };
        const auto graded = [&] {
            const uint top = 2U * slabs.get_array_size() - 1U;
            const uint slice = metal::min(uint(placed.z), top);
            const float4 slab = slabs.sample(linear_clamp, at, slice >> 1U);
            const float share = placed.z - float(slice);
            const bool odd = (slice & 1U) != 0U;
            const float2 low = odd ? slab.zw : slab.xy;
            const auto above = [&] { return odd ? slabs.sample(linear_clamp, at, (slice >> 1U) + 1U).xy : slab.zw; };
            const float2 local = share > 0.0F && slice < top ? metal::mix(low, above(), share) : low;
            return local.y > 0.0F ? (parameters.base_mix == 0.0F ? local.x / local.y : metal::mix(local.x / local.y, broad(), parameters.base_mix)) : broad();
        };
        const float base = parameters.base_mix < 1.0F ? graded() : broad();
        const float level = base - parameters.pivot;
        return metal::fast::exp2(level * ((level > 0.0F ? parameters.highlights : parameters.shadows) - 1.0F) + (placed.x - base) * (parameters.detail - 1.0F));
    };
    const bool adjusted = parameters.highlights != 1.0F || parameters.shadows != 1.0F || parameters.detail != 1.0F;
    output.write(adjusted && color.a > 0.0F ? float4(color.rgb * gain(), color.a) : color, position);
}

[[kernel]] void exposure_half(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> source [[texture(1)]]) {
    const uint2 position = grid_position();
    output.write(float4(source.read(uint2(0, 0)).r), position);
}
