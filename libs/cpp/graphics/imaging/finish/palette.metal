#include "graphics/imaging/finish/dither.h"
#include "graphics/shading/color.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/instantiation.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Entry>
[[gnu::always_inline]] inline auto nearest_color(const Entry entry, const uint entries, const float3 color) -> float3 {
    return entry(nearest_entry(entries, [&](const uint at) { return metal::distance_squared(color, entry(at).rgb); })).rgb;
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel, max_total_threads_per_threadgroup(256)]] void palette_centroids(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> samples [[texture(1)]],
    const metal::texture2d<float, metal::access::read> seeds [[texture(2)]],
    constant uint& passes [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint width [[threads_per_threadgroup]]) {
    constexpr uint entries = palette_limit_clusters;
    threadgroup float4 palette[entries];
    threadgroup metal::atomic_float bins[entries][4];
    const uint count = metal::min(seeds.get_width(), entries);
    const uint2 extent = texture_extent(samples);
    const uint size = extent.x * extent.y;
    const Worker worker{lane, width};
    each_share<entries>(count, worker, [&](const uint slot) { palette[slot] = seeds.read(uint2(slot, 0U)); });
    each(Steps<palette_limit_cluster_passes>(passes), [&](const uint) {
        each_share<entries * 4U>(count * 4U, worker, [&](const uint index) { metal::atomic_store_explicit(&bins[index / 4U][index % 4U], 0.0F, metal::memory_order_relaxed); });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        each_share<entries * palette_limit_cluster_samples>(size, worker, [&](const uint index) {
            const float4 pixel = samples.read(uint2(index % extent.x, index / extent.x));
            const uint slot = nearest_entry(count, [&](const uint at) { return metal::distance_squared(pixel.rgb, palette[at].rgb); });
            const float4 value = float4(pixel.rgb, 1.0F) * metal::saturate(pixel.a);
            each(Steps<4U>(pixel.a > 0.0F ? 4U : 0U), [&](const uint channel) { metal::atomic_fetch_add_explicit(&bins[slot][channel], value[channel], metal::memory_order_relaxed); });
        });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        each_share<entries>(count, worker, [&](const uint slot) {
            const auto read = [&](const auto... channel) { return float4(metal::atomic_load_explicit(&bins[slot][channel], metal::memory_order_relaxed)...); };
            const float4 sum = read(0U, 1U, 2U, 3U);
            palette[slot] = float4(sum.a > 0.0F ? sum.rgb / sum.a : palette[slot].rgb, sum.a / float(size));
        });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    });
    each_share<entries>(count, worker, [&](const uint slot) { output.write(palette[slot], uint2(slot, 0U)); });
}

template <auto& Offset>
[[kernel]] void palette_dithered(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> entries [[texture(2)]],
    constant Palette_parameters& parameters [[buffer(0)]],
    const uint index [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    threadgroup float4 palette[palette_limit_cached];
    const auto entry = cached_table(palette, entries, {index, size.x * size.y});
    const uint colors = table_size(entries);
    const uint2 position = grid_position();
    const float4 color = input.read(position);
    const auto quantized = [&] {
        const float unit = translucency(color.a);
        const float3 straight = color.rgb / unit;
        const auto shifted = [&] {
            const float spread = 1.0F / metal::max(metal::powr(float(colors), 1.0F / 3.0F) - 1.0F, 1.0F);
            const float3 lift = shaped_offset(Offset(parameters.dither, position), 1.0F, metal::saturate(straight) / spread, 1.0F / spread);
            return metal::fma(lift, float3(parameters.strength * spread), straight);
        };
        const float3 nearest = nearest_color(entry, colors, parameters.strength > 0.0F ? shifted() : straight);
        return float4(nearest * unit, color.a);
    };
    output.write(color.a > 0.0F ? quantized() : color, position);
}

INSTANTIATE_KERNEL("palette_ordered", palette_dithered, ordered_offset);
INSTANTIATE_KERNEL("palette_white_noise", palette_dithered, white_offset);
INSTANTIATE_KERNEL("palette_blue_noise", palette_dithered, blue_offset);

[[kernel, required_threads_per_threadgroup(dither_tile_rows, 1, 1)]] void palette_diffusion_kernel(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> entries [[texture(2)]],
    constant Palette_parameters& parameters [[buffer(0)]],
    threadgroup metal::packed_float3* const carry [[threadgroup(0)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_threadgroup]]) {
    threadgroup float4 weights[64];
    threadgroup float4 palette[palette_limit_cached];
    const Worker worker{lane, dither_tile_rows};
    const auto entry = cached_table(palette, entries, worker);
    const uint colors = table_size(entries);
    const auto quantized = [&](const float3 straight, const float3 incoming) {
        const float3 value = straight + incoming;
        const float3 chosen = nearest_color(entry, colors, value);
        return metal::float2x3(chosen, value - chosen);
    };
    diffused(output, input, parameters.dither, parameters.strength, quantized, weights, carry, group, worker);
}
