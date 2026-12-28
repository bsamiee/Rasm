#include "dither.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Void_candidates {
    float4 density;
    uint4 sites;

    static auto none() -> Void_candidates { return {float4(INFINITY), uint4(~0U)}; }

    auto sparsest(const Void_candidates other) const -> Void_candidates {
        const bool4 prefer_other = other.density < density || (other.density == density && other.sites < sites);
        return {metal::select(density, other.density, prefer_other), metal::select(sites, other.sites, prefer_other)};
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [PALETTE_MAPPING]

[[kernel]] void imaging_dithered(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> entries [[texture(2)]],
    constant Quantized& settings [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    threadgroup float4 cached[palette_limit_cached];
    const Quantized held = settings;
    const bool open = metal::is_null_texture(entries);
    const uint colors = open ? 0U : table_size(entries);
    const auto known = cached_table(cached, entries, {lane, size.x * size.y}, [held](const float4 entry) { return float4(rgb_to_oklab(held.light(entry.rgb)), 0.0F); });
    const auto seen = [&](const uint at) { return known(at).rgb; };
    const uint2 position = grid_position();
    const float4 color = input.read(position);
    const float unit = association(color.a);
    const float3 straight = color.rgb / unit;
    const auto mapped = [&] {
        const float3 offset = held.amount != 0.0F || (!open && held.mixture > 1U) ? held.dither(position) : float3(0.0F);
        const auto light = [&](const uint at) { return held.light(table_entry(entries, at).rgb); };
        const auto painted = [&] { return table_entry(entries, palette_entry(held, straight, colors, offset, light, seen)).rgb; };
        return float4((open ? held(straight, offset) : painted()) * unit, color.a);
    };
    output.write(color.a > 0.0F ? mapped() : color, position);
}

// --- [ERROR_DIFFUSION]

[[kernel, required_threads_per_threadgroup(dither_tile_rows, 1, 1)]] void imaging_diffused(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> entries [[texture(2)]],
    constant imaging_diffusion& diffusion [[buffer(0)]],
    threadgroup metal::packed_float3* const carry [[threadgroup(0)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_threadgroup]]) {
    threadgroup float4 cached[palette_limit_cached];
    const Worker worker{lane, dither_tile_rows};
    const Quantized held = diffusion.rounding;
    const uint2 reach(diffusion.columns, diffusion.rows);
    const bool open = metal::is_null_texture(entries);
    const uint colors = open ? 0U : table_size(entries);
    const auto known = cached_table(cached, entries, worker, [held](const float4 entry) { return float4(rgb_to_oklab(held.light(entry.rgb)), 0.0F); });
    const metal::float2x3 limits(held.light(float3(0.0F)), held.light(float3(1.0F)));
    const auto matched = [&](const float3 light) {
        const float3 sought = rgb_to_oklab(light);
        return table_entry(entries, nearest_entry(colors, [&](const uint at) { return metal::distance_squared(sought, known(at).rgb); })).rgb;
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
            const float3 light = metal::clamp(held.light(metal::saturate(source.rgb / coverage)) + float3(carry[slot(local)]) / coverage, limits[0], limits[1]);
            const float3 entry = open ? quantized(transfer_encoded(light, held.curve), held.max_code, float3(0.0F), [&](const float3 code) { return held.light(code); }) : matched(light);
            return coverage * metal::float2x3(entry, light - held.light(entry));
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
                target = metal::packed_float3(float3(target) + error * diffusion.weights[tap]);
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

// --- [RANKING]

[[kernel, required_threads_per_threadgroup(noise_mask_limit_threads, 1, 1)]] void imaging_noise_mask_ranks(metal::texture2d<float, metal::access::read_write> state [[texture(0)]],
    constant imaging_noise_mask_pass& pass [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint simdgroup [[simdgroup_index_in_threadgroup]],
    const uint simdgroups [[simdgroups_per_threadgroup]]) {
    constant imaging_noise_mask& mask = pass.mask;
    threadgroup Void_candidates simd_candidates[noise_mask_limit_threads / least_lanes];
    threadgroup Void_candidates group_candidate;
    const uint3 extent(state.get_width(), state.get_height() / mask.frames, mask.frames);
    const uint frame_texels = extent.x * extent.y;
    const uint texels = frame_texels * extent.z;
    const uint lane_bits = sequence_depth(noise_mask_limit_threads);
    const uint frame_bits = metal::min(lane_bits, sequence_depth(extent.z));
    const uint spatial_bits = lane_bits - frame_bits;
    const uint column_bits = metal::min(spatial_bits, metal::subsat(spatial_bits + sequence_depth(extent.x), sequence_depth(extent.y)) / 2U);
    const uint3 divisions = uint3(1U) << uint3(column_bits, spatial_bits - column_bits, frame_bits);
    const uint3 tile_grid = metal::min(extent, divisions);
    const uint3 tile(lane % tile_grid.x, lane / tile_grid.x % tile_grid.y, lane / (tile_grid.x * tile_grid.y));
    const uint3 first = tile * extent / tile_grid;
    const uint3 tile_extent = (tile + 1U) * extent / tile_grid - first;
    constexpr uint padded_texels = 4U * uint(noise_mask_limit_texels);
    const Steps<padded_texels / uint(noise_mask_limit_threads)> tile_texels(tile.z < tile_grid.z ? tile_extent.x * tile_extent.y * tile_extent.z : 0U);
    const auto tile_texel = [&](const uint slot) { return first + uint3(slot % tile_extent.x, slot / tile_extent.x % tile_extent.y, slot / (tile_extent.x * tile_extent.y)); };
    const auto texture_position = [&](const uint3 at) { return uint2(at.x, at.y + at.z * extent.y); };
    const auto consider = [&](const Void_candidates minimum, const float4 density, const uint2 at) {
        return minimum.sparsest({metal::select(density, float4(INFINITY), density < 0.0F), uint4(at.x + at.y * extent.x)});
    };
    const auto reduce_simdgroup = [](const Void_candidates low) -> Void_candidates {
        const float4 least = metal::simd_min(low.density);
        return {least, metal::simd_min(metal::select(uint4(~0U), low.sites, low.density == least))};
    };
    constexpr uint capacity = 8U;
    metal::array<float4, capacity> cached_density;
    const bool cached = tile_texels.count <= capacity;
    const auto store = [&](const uint slot, const uint2 at, const float4 value) { cached ? static_cast<void>(cached_density[slot] = value) : state.write(value, at); };
    const Void_candidates initial = fold(tile_texels, Void_candidates::none(), [&](const uint slot, const Void_candidates minimum) {
        const uint2 at = texture_position(tile_texel(slot));
        const float4 density = pass.first == 0U ? FLT_EPSILON * FLT_EPSILON * unit_draws(pcg(uint4(at, mask.seed, 0U))) : state.read(at);
        cached || pass.first == 0U ? store(slot, at, density) : void();
        return consider(minimum, density, at);
    });
    const uint updates = uint(noise_mask_limit_visits) / texels - 1U;
    const Steps<noise_mask_limit_steps> steps(metal::min3(pass.steps, metal::subsat(texels, pass.first), updates));
    fold(steps, initial, [&](const uint step, const Void_candidates local_minimum) {
        const auto combine = [](const Void_candidates a, const Void_candidates b) { return a.sparsest(b); };
        const uint4 sites = group_reduced(local_minimum, Void_candidates::none(), simd_candidates, group_candidate, {simdgroup, simdgroups}, reduce_simdgroup, combine).sites;
        const auto density_exponent = [&](const float3 center, const float3 radius) {
            const auto periodic_distance = [](const uint4 points, const uint period, const float middle, const float half_width) {
                const float4 delta = metal::abs(float4(points) - middle);
                return metal::max(metal::min(delta, float(period) - delta) - half_width, 0.0F);
            };
            const float4 dx = periodic_distance(sites % extent.x, extent.x, center.x, radius.x);
            const float4 dy = periodic_distance(sites / extent.x % extent.y, extent.y, center.y, radius.y);
            const float4 dt = periodic_distance(sites / frame_texels, extent.z, center.z, radius.z);
            const float4 x = dx / mask.spread;
            const float4 y = dy / mask.spread;
            const float4 t = dt / mask.persistence;
            return metal::select(float4(INFINITY), 0.5F * (x * x + y * y + t * t), dt == 0.0F || (dx == 0.0F && dy == 0.0F));
        };
        const float3 radius = 0.5F * float3(tile_extent - 1U);
        const float exponent_limit = -metal::log(FLT_MIN);
        const auto update = [&] {
            cached ? void() : state.fence();
            return fold(tile_texels, Void_candidates::none(), [&](const uint slot, const Void_candidates minimum) {
                const uint3 cell = tile_texel(slot);
                const uint2 at = texture_position(cell);
                const float4 density = cached ? cached_density[slot] : state.read(at);
                const float4 gaussian_exponent = density_exponent(float3(cell), float3(0.0F));
                const bool4 update_density = density >= 0.0F && gaussian_exponent < exponent_limit;
                const auto assign_rank = [&] {
                    const float4 increased = metal::select(density, density + metal::exp(-gaussian_exponent), update_density);
                    const float4 next = metal::select(increased, float4(-float(pass.first + step + 1U)), sites == at.x + at.y * extent.x);
                    store(slot, at, next);
                    return next;
                };
                const float4 next = metal::any(update_density) ? assign_rank() : density;
                return step + 1U == steps.count ? minimum : consider(minimum, next, at);
            });
        };
        return tile_texels.count > 0U && metal::any(density_exponent(float3(first) + radius, radius) < exponent_limit) ? update() : local_minimum;
    });
    each(Steps<capacity>(cached ? tile_texels.count : 0U), [&](const uint slot) { state.write(cached_density[slot], texture_position(tile_texel(slot))); });
}

// --- [QUANTILES]

[[kernel]] void imaging_noise_mask_values(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> ranks [[texture(1)]], constant imaging_noise_mask_pass& pass [[buffer(0)]]) {
    const uint2 texel = grid_position();
    const uint2 stored = texture_extent(ranks);
    const float4 level = (-ranks.read(texel) - 0.5F) / float(stored.x * stored.y);
    const Sample_point first{level.xy};
    const auto quantile = [&] {
        switch (pass.mask.domain) {
        case noise_mask_domain_code_uniform:
            return level;
        case noise_mask_domain_code_triangular:
            return triangular_quantile(level);
        case noise_mask_domain_code_normal:
            return normal_quantile(level);
        case noise_mask_domain_code_disc:
            return float4(first.disc(), Sample_point{level.zw}.disc());
        case noise_mask_domain_code_hemisphere:
            return float4(first.hemisphere(), 0.0F);
        case noise_mask_domain_code_sphere:
            return float4(first.sphere(), 0.0F);
        }
    };
    output.write(quantile(), texel);
}
