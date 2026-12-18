#include <metal_stdlib>

#include "graphics/imaging/optics/tone.h"
#include "graphics/shading/primitives.h"

#pragma METAL fp math_mode(relaxed)

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr metal::sampler linear_clamp(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);
constexpr constant uint tone_max_slices = 128U;

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void tone_stops(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> levels [[texture(2)]],
    metal::texture2d<float, metal::access::read> range [[texture(3)]],
    constant Tone_stops& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float raw_level = levels.read(position).r;
    const float level = metal::isfinite(raw_level) ? raw_level : 0.0F;
    const float stop = parameters.density > 0.0F ? metal::clamp((level - range.read(uint2(0, 0)).r) * parameters.density, 0.0F, float(parameters.slices - 2)) : 0.0F;
    output.write(float4(level, metal::max(source.read(position).a, 0.0F), stop, 0.0F), position);
}

[[kernel, max_total_threads_per_threadgroup(256)]] void tone_splat(metal::texture2d_array<float, metal::access::write> slabs [[texture(0)]],
    metal::texture2d<float, metal::access::write> cells [[texture(1)]],
    metal::texture2d<float, metal::access::read> stops [[texture(2)]],
    constant Tone_splat& parameters [[buffer(0)]],
    const uint2 cell [[threadgroup_position_in_grid]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 group [[threads_per_threadgroup]],
    const uint wave [[simdgroup_index_in_threadgroup]],
    const uint waves [[simdgroups_per_threadgroup]]) {
    threadgroup metal::atomic_float bins[8][tone_max_slices * 2U];
    threadgroup float2 totals[tone_max_slices];
    threadgroup metal::atomic_float* const sums = bins[wave];
    const uint slices = metal::min(uint(parameters.slices), tone_max_slices);
    const uint pairs = slices / 2U;
    const uint lane = local.y * group.x + local.x;
    const uint lanes = group.x * group.y;
    each(lane, 2U * slices * waves, lanes, [&](const uint slot) { metal::atomic_store_explicit(&bins[slot % waves][slot / waves], 0.0F, metal::memory_order_relaxed); });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const uint pitch = uint(parameters.pitch);
    const uint2 start = cell * pitch;
    const uint2 limit = metal::min(start + pitch, uint2(stops.get_width(), stops.get_height()));
    each(start.y + local.y, limit.y, group.y, [&](const uint y) {
        each(start.x + local.x, limit.x, group.x, [&](const uint x) {
            const float4 placed = stops.read(uint2(x, y));
            const float weight = placed.y;
            const uint low = metal::min(uint(placed.z), slices - 2U);
            const float above = weight * metal::fract(placed.z);
            const float below = weight - above;
            const float level = placed.x;
            each(0U, uint(below > 0.0F), 1U, [&](const uint) {
                static_cast<void>(metal::atomic_fetch_add_explicit(&sums[2U * low], level * below, metal::memory_order_relaxed));
                static_cast<void>(metal::atomic_fetch_add_explicit(&sums[2U * low + 1U], below, metal::memory_order_relaxed));
            });
            each(0U, uint(above > 0.0F), 1U, [&](const uint) {
                static_cast<void>(metal::atomic_fetch_add_explicit(&sums[2U * (low + 1U)], level * above, metal::memory_order_relaxed));
                static_cast<void>(metal::atomic_fetch_add_explicit(&sums[2U * (low + 1U) + 1U], above, metal::memory_order_relaxed));
            });
        });
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(lane, slices, lanes, [&](const uint slice) {
        const auto combine = [&](const auto& self, const uint index, const float2 sum) -> float2 {
            const float2 term(
                metal::atomic_load_explicit(&bins[index][2U * slice], metal::memory_order_relaxed), metal::atomic_load_explicit(&bins[index][2U * slice + 1U], metal::memory_order_relaxed));
            return index + 1U < waves ? self(self, index + 1U, sum + term) : sum + term;
        };
        totals[slice] = combine(combine, 0U, float2(0.0F));
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(lane, pairs, lanes, [&](const uint pair) { slabs.write(float4(totals[2U * pair], totals[2U * pair + 1U]), cell, pair); });
    each(0U, uint(lane == 0U), 1U, [&](const uint) {
        const auto summed = [&](const auto& self, const uint slice, const float2 total) -> float2 {
            return slice + 1U < slices ? self(self, slice + 1U, total + totals[slice]) : total + totals[slice];
        };
        const float2 total = slices > 0U ? summed(summed, 0U, float2(0.0F)) : float2(0.0F);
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
        const int2 extent(int(input.get_width()), int(input.get_height()));
        const int taps = int(parameters.taps);
        const int origin = -(taps / 2);
        const int2 axis = parameters.vertical != 0U ? int2(0, 1) : int2(1, 0);
        const auto fold = [&](const auto& self, const int index, const float4 sum) -> float4 {
            const int2 at = int2(cell) + (origin + index) * axis;
            const float4 sample = metal::all(at >= 0 && at < extent) ? input.read(uint2(at), slice) : float4(0.0F);
            const float4 next = metal::fma(sample, float4(weights[index]), sum);
            return index + 1 < taps ? self(self, index + 1, next) : next;
        };
        output.write(taps > 0 ? fold(fold, 0, float4(0.0F)) : input.read(cell, slice), cell, slice);
    });
}

[[kernel]] void local_tone(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> stops [[texture(2)]],
    metal::texture2d_array<float, metal::access::sample> slabs [[texture(3)]],
    metal::texture2d<float, metal::access::sample> cells [[texture(4)]],
    constant Local_tone_parameters& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float4 color = source.read(position);
    const auto gain = [&] {
        const float4 placed = stops.read(position);
        const uint slice = uint(placed.z);
        const float2 at = (float2(position) + 0.5F) * parameters.scale;
        const float4 slab = slabs.sample(linear_clamp, at, slice >> 1U);
        const float share = metal::fract(placed.z);
        const bool odd = (slice & 1U) != 0U;
        const float2 low = odd ? slab.zw : slab.xy;
        const auto above = [&] { return odd ? slabs.sample(linear_clamp, at, (slice >> 1U) + 1U).xy : slab.zw; };
        const float2 graded = share > 0.0F ? metal::mix(low, above(), share) : low;
        const auto broad = [&] {
            const float2 smooth = cells.sample(linear_clamp, at).xy;
            return smooth.y > 0.0F ? smooth.x / smooth.y : placed.x;
        };
        const auto adapted = [&] {
            const float local_mean = graded.x / graded.y;
            return parameters.base_mix == 0.0F ? local_mean : metal::mix(local_mean, broad(), parameters.base_mix);
        };
        const float base = graded.y > 0.0F ? adapted() : broad();
        const float level = base - parameters.pivot;
        return metal::fast::exp2(level * ((level > 0.0F ? parameters.highlights : parameters.shadows) - 1.0F) + (placed.x - base) * (parameters.detail - 1.0F));
    };
    output.write(color.a > 0.0F ? float4(color.rgb * gain(), color.a) : color, position);
}

[[kernel]] void exposure_half(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> source [[texture(1)]], const uint2 position [[thread_position_in_grid]]) {
    output.write(float4(source.read(uint2(0, 0)).r), position);
}
