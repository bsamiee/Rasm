#include "graphics/imaging/finish/dither.h"
#include "graphics/imaging/grid.h"
#include "graphics/shading/color.h"
#include "graphics/shading/instantiation.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto ordered_offset(const Palette_parameters parameters, const float3, const float, const uint2 position) -> float3 {
    return float3(ordered_threshold(parameters.dither.thresholds, position, parameters.dither.period));
}

template <auto& Draw>
inline auto noise_offset(const Palette_parameters parameters, const float3 color, const float spread, const uint2 position) -> float3 {
    const float max_code = 1.0F / metal::max(spread, 1.0F / 255.0F);
    return noise_threshold<Draw>(parameters.dither, position, metal::saturate(color) * max_code, max_code);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

template <auto& Offset>
[[kernel]] void palette_dithered(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> entries [[texture(2)]],
    constant Palette_parameters& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint index [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    threadgroup float4 palette[256];
    const auto entry = cached_table(palette, entries, index, size.x * size.y);
    const uint colors = table_size(entries);
    const uint2 position = grid_position(origin);
    const float4 color = unpremultiply_translucent(input.read(position));
    const auto quantized = [&] {
        const float spread = palette_spread(colors);
        const float3 lift = parameters.strength != 0.0F ? spread * parameters.strength * Offset(parameters, color.rgb, spread, position) : float3(0.0F);
        return premultiply_translucent(float4(nearest_color(entry, colors, color.rgb + lift), color.a));
    };
    output.write(color.a == 0.0F ? color : quantized(), position);
}

INSTANTIATE_KERNEL("palette_ordered", palette_dithered, ordered_offset);
INSTANTIATE_KERNEL("palette_white_noise", palette_dithered, noise_offset<white_draws>);
INSTANTIATE_KERNEL("palette_blue_noise", palette_dithered, noise_offset<blue_draws>);

[[kernel, max_total_threads_per_threadgroup(256)]] void palette_centroids(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> samples [[texture(1)]],
    const metal::texture2d<float, metal::access::read> seeds [[texture(2)]],
    constant uint& passes [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint width [[threads_per_threadgroup]]) {
    threadgroup float4 palette[32];
    threadgroup metal::atomic_float bins[32][4];
    const uint count = seeds.get_width();
    const uint2 extent = texture_extent(samples);
    const uint size = extent.x * extent.y;
    each(lane, count, width, [&](const uint slot) { palette[slot] = seeds.read(uint2(slot, 0U)); });
    each(0U, passes, 1U, [&](const uint) {
        each(lane, count * 4U, width, [&](const uint index) { metal::atomic_store_explicit(&bins[index / 4U][index % 4U], 0.0F, metal::memory_order_relaxed); });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        each(lane, size, width, [&](const uint index) {
            const float4 pixel = samples.read(uint2(index % extent.x, index / extent.x));
            each(0U, uint(pixel.a != 0.0F), 1U, [&](const uint) {
                const uint slot = nearest_entry(count, [&](const uint at) { return metal::distance_squared(pixel.rgb, palette[at].rgb); });
                const float4 value = float4(pixel.rgb, 1.0F) * pixel.a;
                each(0U, 4U, 1U, [&](const uint channel) { metal::atomic_fetch_add_explicit(&bins[slot][channel], value[channel], metal::memory_order_relaxed); });
            });
        });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        each(lane, count, width, [&](const uint slot) {
            const auto read = [&](const auto... channel) { return float4(metal::atomic_load_explicit(&bins[slot][channel], metal::memory_order_relaxed)...); };
            const float4 sum = read(0U, 1U, 2U, 3U);
            palette[slot] = float4(sum.a > 0.0F ? sum.rgb / sum.a : palette[slot].rgb, sum.a / float(size));
        });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    });
    each(lane, count, width, [&](const uint slot) { output.write(palette[slot], uint2(slot, 0U)); });
}

[[kernel, max_total_threads_per_threadgroup(32)]] void palette_diffusion_kernel(metal::texture2d<float, metal::access::write> output [[texture(0)]],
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
    const auto weight = cached_table(weights, parameters.dither.weights, lane, lanes);
    const auto entry = cached_table(palette, entries, lane, lanes);
    const uint colors = table_size(entries);
    diffused(output, input, parameters.dither, weight, parameters.strength, [=](const float3 value) { return nearest_color(entry, colors, value); }, carry, group, lane, lanes);
}
