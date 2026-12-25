#include "graphics/imaging/optics/tone.h"
#include "graphics/shading/color.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/numerics/reduction.h"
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
    constexpr uint most = 512U;
    threadgroup metal::atomic_uint counts[equalization_bins];
    threadgroup uint cumulative[equalization_bins];
    const Equalization settings = parameters;
    const uint tile = group.y;
    const uint2 tiles = metal::max(uint2(settings.columns, settings.rows), 1U);
    const uint2 at(tile % tiles.x, tile / tiles.x);
    const uint2 extent = texture_extent(source);
    const uint2 first = at * extent / tiles;
    const uint2 covered = (at + 1U) * extent / tiles - first;
    const uint2 stride = metal::max((covered + most - 1U) / most, 1U);
    const uint2 taps = (covered + stride - 1U) / stride;
    cumulative_histogram(counts, cumulative, index, size.x * size.y, wave, [&](const auto vote) {
        return each_share<most * most>(taps.x * taps.y, index, size.x * size.y, [&](const uint tap) {
            const float4 color = source.read(first + uint2(tap % taps.x, tap / taps.x) * stride);
            const float place = equalization_place(unpremultiply_translucent(color).rgb, settings);
            return vote(metal::min(uint(place * float(equalization_bins)), equalization_bins - 1U), uint(color.a > 0.0F));
        });
    });
    const float total = float(cumulative[equalization_bins - 1U]);
    const auto clipped = [&](const uint bin) {
        return metal::min(float(metal::atomic_load_explicit(&counts[bin], metal::memory_order_relaxed)), settings.limit * total / float(equalization_bins));
    };
    each(Steps<1U>(uint(wave == 0U)), [&](const uint) {
        const float spread = (total - simd_scan<equalization_bins>(equalization_bins, clipped, [](const uint, const float) {})) / float(equalization_bins);
        const auto share = [&](const uint bin) { return clipped(bin) + spread; };
        return simd_scan<equalization_bins>(equalization_bins, share, [&](const uint bin, const float through) {
            curves.write(float4(total > 0.0F ? (through - 0.5F * share(bin)) / total : (float(bin) + 0.5F) / float(equalization_bins)), uint2(bin, tile));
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
        const float2 tiles(settings.columns, settings.rows);
        const float2 tile = metal::clamp(shading::sample_position(position) * tiles / float2(texture_extent(source)) - 0.5F, 0.0F, tiles - 1.0F);
        const float2 near = metal::floor(tile);
        const float2 far = metal::min(near + 1.0F, tiles - 1.0F);
        const auto curve = [&](const float column, const float row) { return curves.sample(curve_row, float2(place * float(equalization_bins), row * tiles.x + column + 0.5F)).r; };
        const float2 rows = metal::mix(float2(curve(near.x, near.y), curve(near.x, far.y)), float2(curve(far.x, near.y), curve(far.x, far.y)), tile.x - near.x);
        const float change = (metal::mix(rows.x, rows.y, tile.y - near.y) - place) * settings.range;
        return float4(color.rgb * metal::exp2(settings.amount * change), color.a);
    };
    output.write(color.a > 0.0F && settings.amount != 0.0F ? lifted() : color, position);
}

[[kernel]] void exposure_half(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> source [[texture(1)]]) {
    output.write(float4(source.read(uint2(0U)).r), grid_position());
}
