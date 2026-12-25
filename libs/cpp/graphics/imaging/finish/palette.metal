#include "graphics/imaging/finish/dither.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/color.h"
#include "graphics/shading/instantiation.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel, max_total_threads_per_threadgroup(256)]] void palette_centroids(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> samples [[texture(1)]],
    const metal::texture2d<float, metal::access::read> seeds [[texture(2)]],
    constant uint& passes [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint width [[threads_per_threadgroup]]) {
    constexpr uint entries = 32U;
    threadgroup float4 palette[entries];
    threadgroup metal::atomic_float bins[entries][4];
    const uint count = seeds.get_width();
    const uint2 extent = texture_extent(samples);
    const uint size = extent.x * extent.y;
    each_share<entries>(count, lane, width, [&](const uint slot) { palette[slot] = seeds.read(uint2(slot, 0U)); });
    each(Steps<64U>(passes), [&](const uint) {
        each_share<entries * 4U>(count * 4U, lane, width, [&](const uint index) { metal::atomic_store_explicit(&bins[index / 4U][index % 4U], 0.0F, metal::memory_order_relaxed); });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        each_share<entries * 64U>(size, lane, width, [&](const uint index) {
            const float4 pixel = samples.read(uint2(index % extent.x, index / extent.x));
            each(Steps<1U>(uint(pixel.a > 0.0F)), [&](const uint) {
                const uint slot = nearest_entry(count, [&](const uint at) { return metal::distance_squared(pixel.rgb, palette[at].rgb); });
                const float4 value = float4(pixel.rgb, 1.0F) * metal::saturate(pixel.a);
                each(Steps<4U>(), [&](const uint channel) { metal::atomic_fetch_add_explicit(&bins[slot][channel], value[channel], metal::memory_order_relaxed); });
            });
        });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        each_share<entries>(count, lane, width, [&](const uint slot) {
            const auto read = [&](const auto... channel) { return float4(metal::atomic_load_explicit(&bins[slot][channel], metal::memory_order_relaxed)...); };
            const float4 sum = read(0U, 1U, 2U, 3U);
            palette[slot] = float4(sum.a > 0.0F ? sum.rgb / sum.a : palette[slot].rgb, sum.a / float(size));
        });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    });
    each_share<entries>(count, lane, width, [&](const uint slot) { output.write(palette[slot], uint2(slot, 0U)); });
}

template <auto& Offset>
[[kernel]] void palette_dithered(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> entries [[texture(2)]],
    constant Palette_parameters& parameters [[buffer(0)]],
    const uint index [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    threadgroup float4 palette[256];
    const auto entry = cached_table(palette, entries, index, size.x * size.y);
    const uint colors = table_size(entries);
    const uint2 position = grid_position();
    const float4 color = input.read(position);
    const auto quantized = [&] {
        const float unit = translucency(color.a);
        const float3 straight = color.rgb / unit;
        const auto shifted = [&] {
            const float spread = palette_spread(colors);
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

[[kernel, required_threads_per_threadgroup(32, 1, 1)]] void palette_diffusion_kernel(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> entries [[texture(2)]],
    constant Palette_parameters& parameters [[buffer(0)]],
    threadgroup metal::packed_float3* const carry [[threadgroup(0)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    threadgroup float4 weights[64];
    threadgroup float4 palette[256];
    const uint lanes = size.x * size.y;
    const auto weight = cached_table(weights, parameters.dither.weights, lane, lanes, parameters.strength != 0.0F);
    const auto entry = cached_table(palette, entries, lane, lanes);
    const uint colors = table_size(entries);
    const auto quantized = [&](const float3 straight, const float3 incoming) {
        const float3 value = straight + incoming;
        const float3 chosen = nearest_color(entry, colors, value);
        return metal::float2x3(chosen, value - chosen);
    };
    diffused(output, input, parameters.dither, weight, parameters.strength, quantized, carry, group, lane, lanes);
}
