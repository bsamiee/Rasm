#include "dither.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [PALETTE_CLUSTERING]

[[kernel, max_total_threads_per_threadgroup(palette_limit_cluster_threads)]] void palette_centroids(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> samples [[texture(1)]],
    const metal::texture2d<float, metal::access::read> seeds [[texture(2)]],
    constant uint& passes [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint width [[threads_per_threadgroup]]) {
    constexpr uint entries = palette_limit_clusters;
    threadgroup float4 palette[entries];
    threadgroup float3 perceived[entries];
    threadgroup metal::atomic_float bins[entries][4];
    const uint count = metal::min(seeds.get_width(), entries);
    const uint2 extent = texture_extent(samples);
    const uint size = extent.x * extent.y;
    const Worker worker{lane, width};
    const auto placed = [&](const uint slot, const float4 mean) {
        palette[slot] = mean;
        perceived[slot] = rgb_to_oklab(mean.rgb);
    };
    each_share<entries>(count, worker, [&](const uint slot) { placed(slot, seeds.read(uint2(slot, 0U))); });
    each(Steps<palette_limit_cluster_passes>(passes), [&](const uint) {
        each_share<entries * 4U>(count * 4U, worker, [&](const uint index) { metal::atomic_store_explicit(&bins[index / 4U][index % 4U], 0.0F, metal::memory_order_relaxed); });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        each_share<palette_limit_cluster_turns>(size, worker, [&](const uint index) {
            const float4 pixel = samples.read(uint2(index % extent.x, index / extent.x));
            const float3 seen = rgb_to_oklab(pixel.rgb);
            const uint slot = nearest_entry<entries>(count, [&](const uint at) { return metal::distance_squared(seen, perceived[at]); });
            const float4 value = float4(pixel.rgb, 1.0F) * metal::saturate(pixel.a);
            each(Steps<4U>(pixel.a > 0.0F ? 4U : 0U), [&](const uint channel) { metal::atomic_fetch_add_explicit(&bins[slot][channel], value[channel], metal::memory_order_relaxed); });
        });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        each_share<entries>(count, worker, [&](const uint slot) {
            const auto read = [&](const auto... channel) { return float4(metal::atomic_load_explicit(&bins[slot][channel], metal::memory_order_relaxed)...); };
            const float4 sum = read(0U, 1U, 2U, 3U);
            placed(slot, float4(sum.a > 0.0F ? sum.rgb / sum.a : palette[slot].rgb, sum.a / float(size)));
        });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    });
    each_share<entries>(count, worker, [&](const uint slot) { output.write(palette[slot], uint2(slot, 0U)); });
}

// --- [PALETTE_MAPPING]

template <bool Leveled>
[[kernel]] void color_dithered(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> entries [[texture(2)]],
    constant Quantized& settings [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    threadgroup float4 cached[palette_limit_cached];
    const Quantized held = settings;
    const auto light = [&](const uint at) { return held.curve(table_entry(entries, at).rgb); };
    const bool open = Leveled && metal::is_null_texture(entries);
    const uint colors = open ? 0U : table_size(entries);
    const auto seen_entry = [&](const uint at) { return float4(rgb_to_oklab(light(at)), 0.0F); };
    each_share<palette_limit_cached>(metal::min(colors, uint(palette_limit_cached)), {lane, size.x * size.y}, [&](const uint at) { cached[at] = seen_entry(at); });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const auto perceived = [&](const uint at) { return at < palette_limit_cached ? cached[at] : seen_entry(at); };
    const uint2 position = grid_position();
    const float4 color = input.read(position);
    const float unit = association(color.a);
    const float3 straight = color.rgb / unit;
    const auto offset = [&] { return held.amount != 0.0F ? held.dither(position) : float3(0.0F); };
    const auto nearest = [&] {
        const float levels = metal::max(metal::powr(float(colors), 1.0F / 3.0F) - 1.0F, 1.0F);
        const float3 seen = rgb_to_oklab(held.curve(straight + held.lifted(straight, levels, offset()) / levels));
        return table_entry(entries, nearest_entry(colors, [&](const uint at) { return metal::distance_squared(seen, perceived(at).rgb); })).rgb;
    };
    const auto mixed = [&] {
        constexpr uint most = palette_limit_mixture;
        struct Part {
            uint entry;
            float luma;
        };
        metal::array<Part, most> parts;
        const uint count = metal::min(held.mixture, most);
        const float3 goal = held.curve(straight);
        fold(Steps<most>(count), float3(0.0F), [&](const uint part, const float3 owed) {
            const float3 seen = rgb_to_oklab(goal + held.amount * owed);
            const uint entry = nearest_entry<palette_limit_cached>(metal::min(colors, uint(palette_limit_cached)), [&](const uint at) { return metal::distance_squared(seen, perceived(at).rgb); });
            const float3 taken = light(entry);
            parts[part] = {entry, luminance(taken)};
            return owed + goal - taken;
        });
        const uint wanted = metal::min(uint((held.dither(position).x + 0.5F) * float(count)), count - 1U);
        const uint chosen = fold(Steps<most>(count), parts[0].entry, [&](const uint part, const uint found) {
            const Part own = parts[part];
            const uint darker =
                fold(Steps<most>(count), 0U, [&](const uint other, const uint sum) { return sum + uint(parts[other].luma < own.luma || (parts[other].luma == own.luma && other < part)); });
            return darker == wanted ? own.entry : found;
        });
        return table_entry(entries, chosen).rgb;
    };
    const auto mapped = [&] { return float4((open ? held(straight, offset()) : held.mixture > 1U ? mixed() : nearest()) * unit, color.a); };
    output.write(color.a > 0.0F ? mapped() : color, position);
}

INSTANTIATE("imaging_dithered", kernel, color_dithered, true);
INSTANTIATE("palette_mapped", kernel, color_dithered, false);

// --- [ERROR_DIFFUSION]

template <typename Weight>
[[gnu::always_inline]] static inline auto diffuse_tile(const metal::texture2d<float, metal::access::write> output,
    const metal::texture2d<float, metal::access::read> input,
    const metal::texture2d<float, metal::access::read> entries,
    threadgroup metal::packed_float3* const carry,
    threadgroup float4 (&cached)[palette_limit_cached],
    const uint2 group,
    const Worker worker,
    const Quantized held,
    const uint2 reach,
    const Weight weight) -> void {
    const Code_curve curve = held.curve;
    const bool open = metal::is_null_texture(entries);
    const uint colors = open ? 0U : table_size(entries);
    each_share<palette_limit_cached>(metal::min(colors, uint(palette_limit_cached)), worker, [&](const uint at) { cached[at] = float4(rgb_to_oklab(curve(table_entry(entries, at).rgb)), 0.0F); });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const metal::float2x3 limits(curve(float3(0.0F)), curve(float3(1.0F)));
    const auto matched = [&](const float3 light) {
        const float3 seen = rgb_to_oklab(light);
        return table_entry(entries, nearest_entry<palette_limit_cached>(colors, [&](const uint at) { return metal::distance_squared(seen, cached[at].rgb); })).rgb;
    };
    const uint2 extent = texture_extent(output);
    const uint before = uint(held.dither.offset);
    const uint2 start = grid_group(group, uint2(dither_tile_rows, 1U)) * uint2(dither_tile_width, dither_tile_height);
    const uint2 end = metal::min(start + uint2(dither_tile_width, dither_tile_height), extent);
    const uint2 origin = metal::subsat(start, uint2(dither_tile_apron));
    const uint2 size = metal::min(uint2(end.x + dither_tile_apron, end.y), extent) - origin;
    const uint lag = metal::clamp(reach.x, 1U, metal::min(size.x, uint(dither_tile_reach)));
    const uint rows = metal::clamp(reach.y, 1U, size.y);
    const auto slot = [&](const uint2 at) { return at.y % rows * size.x + at.x; };
    each_share<dither_tile_span>(rows * size.x, worker, [&](const uint index) { carry[index] = metal::packed_float3(0.0F); });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const auto placed = [&](const uint2 local) {
        const uint2 at = origin + local;
        const float4 source = input.read(at);
        const float coverage = association(source.a);
        const auto rounded = [&] {
            const float3 light = metal::clamp(curve(metal::saturate(source.rgb / coverage)) + float3(carry[slot(local)]) / coverage, limits[0], limits[1]);
            const float3 entry = open ? quantized(curve.encoded(light), held.max_code, float3(0.0F), curve) : matched(light);
            return coverage * metal::float2x3(entry, light - curve(entry));
        };
        const metal::float2x3 coded = source.a > 0.0F ? rounded() : metal::float2x3(source.rgb, float3(0.0F));
        const float3 error = held.amount * coded[1];
        carry[slot(local)] = metal::packed_float3(0.0F);
        metal::all(at >= start && at < end) ? output.write(float4(coded[0], source.a), at) : void();
        each(Steps<palette_limit_weights>(metal::any(error != 0.0F) ? reach.x * metal::min(rows, size.y - local.y) : 0U), [&](const uint tap) {
            const uint2 step(tap % reach.x, tap / reach.x);
            const uint first = step.y == 0U ? before + 1U : metal::subsat(before, local.x);
            const auto spread = [&] {
                threadgroup metal::packed_float3& target = carry[slot(local + step - uint2(before, 0U))];
                target = metal::packed_float3(float3(target) + error * weight(tap));
            };
            (step.x >= first && step.x < size.x + before - local.x) ? spread() : void();
        });
    };
    each(Steps<dither_tile_span + dither_tile_reach*(dither_tile_rows - 1U)>(size.x + lag * (size.y - 1U)), [&](const uint step) {
        const uint first = metal::subsat(step + lag, size.x) / lag;
        each_share<1U>(metal::subsat(metal::min(size.y, step / lag + 1U), first), worker, [&](const uint row) { placed(uint2(step - lag * (first + row), first + row)); });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    });
}

[[kernel, required_threads_per_threadgroup(dither_tile_rows, 1, 1)]] void imaging_diffused(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> entries [[texture(2)]],
    constant imaging_diffusion& diffusion [[buffer(0)]],
    threadgroup metal::packed_float3* const carry [[threadgroup(0)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_threadgroup]]) {
    threadgroup float4 cached[palette_limit_cached];
    const auto weight = [&](const uint tap) { return diffusion.weights[tap]; };
    diffuse_tile(output, input, entries, carry, cached, group, {lane, dither_tile_rows}, diffusion.rounding, uint2(diffusion.columns, diffusion.rows), weight);
}

[[kernel, required_threads_per_threadgroup(dither_tile_rows, 1, 1)]] void diffused(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> entries [[texture(2)]],
    constant Quantized& settings [[buffer(0)]],
    threadgroup metal::packed_float3* const carry [[threadgroup(0)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_threadgroup]]) {
    threadgroup float4 weights[palette_limit_weights];
    threadgroup float4 cached[palette_limit_cached];
    const Worker worker{lane, dither_tile_rows};
    const auto table = cached_table(weights, settings.dither.weights, worker);
    const auto weight = [&](const uint tap) { return table(tap).x; };
    diffuse_tile(output, input, entries, carry, cached, group, worker, settings, texture_extent(settings.dither.weights), weight);
}
