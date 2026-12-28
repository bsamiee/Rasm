#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "tones.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint tone_bins = 64U;
constexpr constant float display_gamma = 2.2F;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel, max_total_threads_per_threadgroup(tile_tone_threads)]] void tile_tones(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    constant Tile_tones_parameters& parameters [[buffer(0)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint index [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]],
    const uint wave [[simdgroup_index_in_threadgroup]],
    const uint waves [[simdgroups_per_threadgroup]]) {
    threadgroup metal::atomic_uint counts[tone_bins];
    threadgroup uint cumulative[tone_bins];
    threadgroup float2 extrema[group_waves];
    threadgroup float2 merged;
    const uint2 grid = uint2(parameters.columns, parameters.rows);
    const uint2 tile = grid_group(group, size);
    const uint2 extent = texture_extent(source);
    const auto boundary = [&](const uint2 at) { return at * extent / grid; };
    const uint2 start = boundary(tile);
    const uint2 span = boundary(tile + 1U) - start;
    const Worker worker{index, size.x * size.y};
    const auto reduce_luminance = [&](const auto initial, const auto accumulate) {
        constexpr uint samples_per_thread = (uint(tile_tone_pixels) + uint(tile_tone_threads) - 1U) / uint(tile_tone_threads);
        return fold_share<samples_per_thread>(span.x * span.y, worker, initial, [&](const uint offset, const auto held) __attribute__((always_inline)) {
            const float4 color = unpremultiply(source.read(start + uint2(offset % span.x, offset / span.x)));
            const float y = metal::dot(color.rgb, float3(parameters.luminance));
            return color.a > 0.0F && present(color) && metal::isfinite(y) ? accumulate(held, metal::saturate(y)) : held;
        });
    };
    const auto extremes = [&] {
        const float2 none(-INFINITY);
        const auto greater = [](const float2 left, const float2 right) { return metal::max(left, right); };
        const float2 own = reduce_luminance(none, [](const float2 held, const float y) { return metal::max(held, float2(-y, y)); });
        const float2 ends = group_reduced(own, none, extrema, merged, {wave, waves}, [](const float2 value) { return metal::simd_max(value); }, greater);
        return float2(-ends.x, ends.y);
    };
    const auto ranked = [&] {
        cumulative_histogram(counts, cumulative, worker, wave, [&](const auto vote) {
            return reduce_luminance(0U, [&](const uint, const float y) { return vote(uint(metal::powr(y, 1.0F / display_gamma) * float(tone_bins - 1U) + 0.5F), 1U); });
        });
        const auto quantile = [&](const float share) {
            return metal::powr(float(histogram_rank(tone_bins, share, [&](const uint at) { return cumulative[at]; })) / float(tone_bins - 1U), display_gamma);
        };
        return index == 0U && cumulative[tone_bins - 1U] > 0U ? float2(quantile(parameters.low), quantile(parameters.high)) : float2(NAN);
    };
    const float2 tones = parameters.low == 0.0F && parameters.high == 1.0F ? extremes() : ranked();
    index == 0U ? output.write(present(tones) ? float4(tones, 0.0F, 1.0F) : float4(0.0F), tile) : void();
}
