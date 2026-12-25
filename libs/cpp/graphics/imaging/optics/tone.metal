#include <metal_stdlib>

#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/grid.h"
#include "graphics/imaging/optics/tone.h"
#include "graphics/shading/color.h"
#include "graphics/shading/sampling.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler curve_row(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void equalization_curves(metal::texture2d<float, metal::access::write> curves [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    constant Equalization& parameters [[buffer(0)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint index [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]],
    const uint wave [[simdgroup_index_in_threadgroup]]) {
    threadgroup metal::atomic_uint counts[equalization_bins];
    threadgroup uint cumulative[equalization_bins];
    const Equalization settings = parameters;
    const uint2 tiles(settings.columns, settings.rows);
    const uint tile = group.y;
    const uint stride = size.x * size.y;
    const uint2 at(tile % tiles.x, tile / tiles.x);
    const uint2 extent = texture_extent(source);
    const uint2 first = at * extent / tiles;
    const uint2 covered = (at + 1U) * extent / tiles - first;
    cumulative_histogram(counts, cumulative, index, stride, wave, [&](const auto vote) {
        return each(index, covered.x * covered.y, stride, [&](const uint pixel) {
            const float4 color = source.read(first + uint2(pixel % covered.x, pixel / covered.x));
            const float place = equalization_place(unpremultiply_translucent(color).rgb, settings);
            return vote(metal::min(uint(place * float(equalization_bins)), equalization_bins - 1U), uint(color.a > 0.0F));
        });
    });
    const float total = float(cumulative[equalization_bins - 1U]);
    const float ceiling = settings.limit * total / float(equalization_bins);
    const auto counted = [&](const uint bin) { return bin < equalization_bins ? float(metal::atomic_load_explicit(&counts[bin], metal::memory_order_relaxed)) : 0.0F; };
    each(wave, 1U, 1U, [&](const uint) {
        const uint width = metal::simd_sum(1U);
        const uint lane = metal::simd_prefix_exclusive_sum(1U);
        const float kept = fold(0U, equalization_bins, width, 0.0F, [&](const uint base, const float held) { return held + metal::simd_sum(metal::min(counted(base + lane), ceiling)); });
        const float spread = (total - kept) / float(equalization_bins);
        fold(0U, equalization_bins, width, 0.0F, [&](const uint base, const float held) {
            const uint bin = base + lane;
            const float share = metal::min(counted(bin), ceiling) + spread;
            const float through = held + metal::simd_prefix_inclusive_sum(share);
            const float place = (float(bin) + 0.5F) / float(equalization_bins);
            each(bin, equalization_bins, equalization_bins, [&](const uint) { curves.write(float4(total > 0.0F ? (through - 0.5F * share) / total : place), uint2(bin, tile)); });
            return held + metal::simd_sum(share);
        });
    });
}

[[kernel]] void equalized(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::sample> curves [[texture(2)]],
    constant Equalization& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Equalization settings = parameters;
    const float4 color = source.read(position);
    const auto lifted = [&] {
        const float place = equalization_place(unpremultiply_translucent(color).rgb, settings);
        const float2 last = float2(settings.columns, settings.rows) - 1.0F;
        const float2 tile = metal::clamp((float2(position) + 0.5F) * (last + 1.0F) / float2(texture_extent(source)) - 0.5F, 0.0F, last);
        const float2 near = metal::floor(tile);
        const float2 far = metal::min(near + 1.0F, last);
        const auto curve = [&](const float column, const float row) {
            return curves.sample(curve_row, float2(place * float(equalization_bins), row * float(settings.columns) + column + 0.5F)).r;
        };
        const float2 rows = metal::mix(float2(curve(near.x, near.y), curve(near.x, far.y)), float2(curve(far.x, near.y), curve(far.x, far.y)), tile.x - near.x);
        const float change = (metal::mix(rows.x, rows.y, tile.y - near.y) - place) * settings.range;
        return float4(color.rgb * metal::exp2(settings.amount * change), color.a);
    };
    output.write(color.a > 0.0F && settings.amount != 0.0F ? lifted() : color, position);
}

[[kernel]] void exposure_half(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> source [[texture(1)]]) {
    const uint2 position = grid_position();
    output.write(float4(source.read(uint2(0, 0)).r), position);
}
