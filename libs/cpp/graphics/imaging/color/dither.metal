#include "graphics/imaging/color/dither.h"
#include "graphics/shading/color.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/perceptual.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel, max_total_threads_per_threadgroup(256)]] void palette_centroids(metal::texture2d<float, metal::access::write> output [[texture(0)]],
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
        each_share<entries * palette_limit_cluster_samples>(size, worker, [&](const uint index) {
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

[[kernel]] void palette_mapped(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> entries [[texture(2)]],
    constant Quantized& settings [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    threadgroup float4 cached[palette_limit_cached];
    const Quantized held = settings;
    const auto light = [&](const uint at) { return held.curve(table_entry(entries, at).rgb); };
    const auto perceived = cached_table(cached, entries, {lane, size.x * size.y}, [=](const float4 entry) { return float4(rgb_to_oklab(held.curve(entry.rgb)), 0.0F); });
    const uint colors = table_size(entries);
    const uint2 position = grid_position();
    const float4 color = input.read(position);
    const float unit = translucency(color.a);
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
            parts[part] = {entry, rec709_luma(taken)};
            return owed + goal - taken;
        });
        const uint wanted = metal::min(uint((held.dither(position).x + 0.5F) * float(count)), count - 1U);
        const uint chosen = fold(Steps<most>(count), parts[0].entry, [&](const uint part, const uint found) {
            const Part own = parts[part];
            const uint darker = fold(Steps<most>(count), 0U, [&](const uint other, const uint sum) { return sum + uint(parts[other].luma < own.luma || (parts[other].luma == own.luma && other < part)); });
            return darker == wanted ? own.entry : found;
        });
        return table_entry(entries, chosen).rgb;
    };
    const auto mapped = [&] { return float4((held.mixture > 1U ? mixed() : nearest()) * unit, color.a); };
    output.write(color.a > 0.0F ? mapped() : color, position);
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
    const Quantized held = settings;
    const Dither_parameters dither = held.dither;
    const Code_curve curve = held.curve;
    const bool open = metal::is_null_texture(entries);
    const uint colors = open ? 0U : table_size(entries);
    const auto perceived = [&](const uint at) { return at < palette_limit_cached ? cached[at].rgb : rgb_to_oklab(curve(table_entry(entries, at).rgb)); };
    each_share<palette_limit_cached>(metal::min(colors, uint(palette_limit_cached)), worker, [&](const uint at) { cached[at] = float4(rgb_to_oklab(curve(table_entry(entries, at).rgb)), 0.0F); });
    const auto weight = cached_table(weights, dither.weights, worker);

    const metal::float2x3 limits(curve(float3(0.0F)), curve(float3(1.0F)));
    const auto matched = [&](const float3 light) {
        const float3 seen = rgb_to_oklab(light);
        return table_entry(entries, nearest_entry(colors, [&](const uint at) { return metal::distance_squared(seen, perceived(at)); })).rgb;
    };
    const uint2 extent = texture_extent(output);
    const uint2 reach = texture_extent(dither.weights);
    const uint before = uint(dither.offset);
    const uint2 start = group * uint2(dither_tile_width, dither_tile_height);
    const uint2 end = metal::min(start + uint2(dither_tile_width, dither_tile_height), extent);
    const uint2 origin = metal::subsat(start, uint2(dither_tile_apron));
    const uint2 size = metal::min(uint2(end.x + dither_tile_apron, end.y), extent) - origin;
    const uint lag = metal::clamp(reach.x, 1U, size.x);
    const uint rows = metal::clamp(reach.y, 1U, size.y);
    const auto slot = [&](const uint2 at) { return at.y % rows * size.x + at.x; };
    each_share<dither_tile_span>(rows * size.x, worker, [&](const uint index) { carry[index] = metal::packed_float3(0.0F); });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const auto placed = [&](const uint2 local) {
        const uint2 at = origin + local;
        const float4 source = input.read(at);
        const float coverage = translucency(source.a);
        const auto rounded = [&] {
            const float3 light = metal::clamp(curve(metal::saturate(source.rgb / coverage)) + float3(carry[slot(local)]) / coverage, limits[0], limits[1]);
            const float3 entry = open ? quantized(curve.encoded(light), held.max_code, float3(0.0F), curve) : matched(light);
            return coverage * metal::float2x3(entry, light - curve(entry));
        };
        const metal::float2x3 coded = source.a > 0.0F ? rounded() : metal::float2x3(source.rgb, float3(0.0F));
        const float3 error = held.amount * coded[1];
        carry[slot(local)] = metal::packed_float3(0.0F);
        metal::all(at >= start && at < end) ? output.write(float4(coded[0], source.a), at) : void();
        each(Steps<dither_tile_rows>(metal::any(error != 0.0F) ? metal::min(rows, size.y - local.y) : 0U), [&](const uint row) {
            const uint first = row == 0U ? before + 1U : metal::subsat(before, local.x);
            each(Steps<dither_tile_span>(metal::subsat(metal::min(reach.x, size.x + before - local.x), first)), [&](const uint tap) {
                const uint column = first + tap;
                threadgroup metal::packed_float3& target = carry[slot(local + uint2(column, row) - uint2(before, 0U))];
                target = metal::packed_float3(float3(target) + error * weight(row * reach.x + column).x);
            });
        });
    };
    each(Steps<dither_tile_span * dither_tile_rows>(size.x + lag * (size.y - 1U)), [&](const uint step) {
        const uint first = metal::subsat(step + lag, size.x) / lag;
        each_share<1U>(metal::subsat(metal::min(size.y, step / lag + 1U), first), worker, [&](const uint row) { placed(uint2(step - lag * (first + row), first + row)); });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    });
}
