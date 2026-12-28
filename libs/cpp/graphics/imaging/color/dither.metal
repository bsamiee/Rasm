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

// --- [VALUES] --------------------------------------------------------------------------

constant bool plates [[function_constant(imaging_dither_constant_plates)]];

// --- [TYPES] ---------------------------------------------------------------------------

struct Rounding_step {
    float4 code;
    float4 nearer;
    float4 way;
    float4 share;
};

struct Front_row {
    int row;
    int way;
    int length;
    int phase;

    static auto heading(const int row) -> int { return 1 - 2 * (row & 1); }

    static auto of(const uint index, const imaging_diffusion_pass pass, const int first_row) -> Front_row {
        constexpr int rows = imaging_diffusion_front_rows;
        const int shift = pass.run == 0U ? rows : 0;
        const int side = 1 - 2 * int(index % pass.sides);
        const int row = ((first_row + shift) & (-2 * rows)) - shift + 2 * rows * int(index / pass.sides) + side * int(pass.distance);
        return {row, pass.sides > 1U ? side : 0, int(pass.length), int(pcg(uint3(uint(row), pass.run, 0U)).x & (pass.length - 1U))};
    }

    auto first_place(const int first_column, const int width) const -> int { return ((heading(row) > 0 ? first_column : 1 - first_column - width) + phase) & -length; }

    auto column(const int place) const -> int { return heading(row) * (place - phase); }
};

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
    constant imaging_quantized& settings [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    threadgroup float4 cached[imaging_dither_palette_limit_cached];
    const imaging_quantized held = settings;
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

[[kernel]] void imaging_diffused(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read_write> errors [[texture(1)]],
    metal::texture2d<float, metal::access::read> input [[texture(2)]],
    metal::texture2d<float, metal::access::read> entries [[texture(3)]],
    metal::texture2d<float, metal::access::sample> standing [[texture(4)]],
    metal::texture2d<float, metal::access::read_write> laid [[texture(5)]],
    constant imaging_dither& settings [[buffer(0)]],
    constant imaging_diffusion_pass& pass [[buffer(1)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    constexpr float sparse = 0.1F;
    constexpr float opening_width = 0.5F;
    constexpr float zero_code = 128.0F / 255.0F;
    threadgroup float4 cached[imaging_dither_palette_limit_cached];
    constant imaging_error_diffusion& spread = settings.errors;
    const imaging_quantized held = settings.rounding;
    const bool open = metal::is_null_texture(entries);
    const uint colors = open ? 0U : table_size(entries);
    const auto known = cached_table(cached, entries, {lane, size.x * size.y}, [held](const float4 entry) { return float4(rgb_to_oklab(held.light(entry.rgb)), 0.0F); });
    const auto lit = [&](const float4 code) { return plates ? code : float4(held.light(code.rgb), 0.0F); };
    const float4 darkest = lit(float4(0.0F));
    const float4 brightest = lit(float4(1.0F));
    const auto between_levels = [&](const float4 light) {
        const float4 bounded = metal::clamp(light, darkest, brightest);
        const float4 scaled = held.max_code * metal::saturate(plates ? bounded : float4(transfer_encoded(bounded.rgb, held.curve), 0.0F));
        const float4 below = metal::min(metal::floor(scaled), metal::max(held.max_code - 1.0F, 0.0F));
        const float4 nearer = lit(below / held.max_code);
        const float4 way = lit((below + 1.0F) / held.max_code) - nearer;
        return Rounding_step{below / held.max_code, nearer, way, safe_div(light - nearer, way)};
    };
    const auto nearest = [&](const float4 light) {
        const float3 sought = rgb_to_oklab(metal::clamp(light, darkest, brightest).rgb);
        const float4 code = table_entry(entries, nearest_entry(colors, [&](const uint at) { return metal::distance_squared(sought, known(at).rgb); }));
        return Rounding_step{code, lit(code), float4(0.0F), float4(0.0F)};
    };
    const auto between_entries = [&](const float4 light) {
        const Rounding_step first = nearest(light);
        const float3 away = light.rgb - first.nearer.rgb;
        const float4 farther = fold(Steps<imaging_dither_palette_limit_entries>(colors), float4(0.0F), [&](const uint at, const float4 best) {
            const float3 way = held.light(table_entry(entries, at).rgb) - first.nearer.rgb;
            const float share = safe_div(metal::dot(way, away), metal::length_squared(way));
            return share > best.w ? float4(way, share) : best;
        });
        return Rounding_step{first.code, first.nearer, float4(farther.rgb, 0.0F), float4(farther.w)};
    };
    const auto rounded = [&](const float4 light) {
        const Rounding_step step = open ? between_levels(light) : nearest(light);
        const float4 up = float4(step.share >= 0.5F);
        return Rounding_step{step.code + up / held.max_code, step.nearer + up * step.way, float4(0.0F), float4(0.0F)};
    };
    const uint2 extent = texture_extent(errors);
    const float2 ratio(pass.ratio);
    const int2 origin(int(held.dither.origin.x), int(held.dither.origin.y));
    const uint2 cell = grid_position();
    const Front_row row = Front_row::of(cell.y, pass, origin.y);
    const bool opens = pass.distance == 0U;
    const int first_place = row.first_place(origin.x, int(extent.x)) + int(cell.x) * row.length;
    const uint own = spread.offset + 1U;
    const uint ahead = spread.columns - own;
    const uint later = metal::min(spread.columns * pass.rows, uint(imaging_dither_palette_limit_weights)) - spread.columns;
    const auto weighed = [&](const uint from, const uint count) {
        return fold(Steps<imaging_dither_palette_limit_weights>(count), 0.0F, [&](const uint tap, const float sum) { return sum + spread.weights[from + tap]; });
    };
    const float whole = held.amount * weighed(own, ahead + later);
    const float across = weighed(spread.columns, metal::min(later, spread.columns * (uint(imaging_diffusion_front_rows) - pass.distance)));
    const auto inside = [&](const int2 at) { return metal::all(at >= 0) && metal::all(at < int2(extent)); };
    const auto placed = [&](const uint place) { return int2(row.column(first_place + int(place)), row.row) - origin; };
    const auto stored = [](const float4 error) { return plates ? 0.25F * error + zero_code : error; };
    const auto restored = [](const float4 kept) { return plates ? 4.0F * (kept - zero_code) : kept; };
    const auto arriving = [&](const int2 at) {
        return fold(Steps<2U>(), float4(0.0F), [&](const uint side, const float4 other) {
            const int back = 2 * int(side) - 1;
            const auto taken = [&](const uint tap, const float4 sum) {
                const int step = int(tap / spread.columns) + 1;
                const int source = at.y + back * step;
                const int2 from(at.x - Front_row::heading(source + origin.y) * (int(tap % spread.columns) - int(spread.offset)), source);
                const bool passes = inside(from) && (opens ? pass.run > 0U : step <= int(pass.distance));
                return passes ? sum + spread.weights[spread.columns + tap] * restored(errors.read(uint2(from))) : sum;
            };
            return fold(Steps<imaging_dither_palette_limit_weights>(row.way == back ? 0U : later), other, taken);
        });
    };
    const auto diffuse = [&] {
        const Steps<imaging_diffusion_front_line> places(uint(row.length));
        metal::array<float4, imaging_diffusion_front_line> passed;
        const auto mean = [&] {
            const float count = fold(places, 0.0F, [&](const uint place, const float sum) { return sum + float(inside(placed(place))); });
            return fold(places, float4(0.0F), [&](const uint place, const float4 sum) { return sum + passed[place]; }) / metal::max(count, 1.0F);
        };
        each(places, [&](const uint place) {
            const int2 at = placed(place);
            passed[place] = inside(at) ? arriving(at) : float4(0.0F);
        });
        const float4 handed = opens ? mean() : float4(0.0F);
        const float4 phases = unit_draws(uint(row.row), spread.seed);
        const auto round_pixel = [&](const uint place, const int2 at, const float4 beside) {
            const float4 source = plates ? area_average(input, graphics::shading::sample_position(uint2(at + origin)) * ratio, metal::max(ratio, 1.0F)) : input.read(uint2(at));
            const float coverage = plates ? 1.0F : association(source.a);
            const float4 tone = plates ? source : lit(metal::saturate(source / coverage));
            const Rounding_step step = open ? between_levels(tone) : between_entries(tone);
            const float4 rarity = metal::saturate(metal::min(step.share, 1.0F - step.share)) / sparse;
            const float4 width = metal::max(1.0F - rarity, metal::max(spread.jitter, opens ? opening_width : 0.0F));
            const float4 even = lanes_of<4, float>([&](const int channel) { return golden_sequence(uint(at.x + origin.x), phases[channel]); });
            const float4 draws = (opens ? even : unit_draws(int4(at + origin, 0, 0), spread.seed)) - 0.5F;
            const float4 along = fold(Steps<imaging_dither_palette_limit_weights>(metal::min(ahead, place)), float4(0.0F), [&](const uint tap, const float4 sum) {
                return sum + spread.weights[own + tap] * passed[place - 1U - tap];
            });
            const float4 arrived = opens ? metal::saturate(1.0F - 0.5F * rarity) * (passed[place] - handed) : passed[place];
            const float4 settled =
                (metal::is_null_texture(standing) ? float4(0.0F) : restored(standing.sample(edge_linear, graphics::shading::sample_position(uint2(at)) / float(imaging_diffusion_front_rows))))
                / coverage;
            const float4 wanted = metal::clamp(tone + settled + (along + arrived) / coverage, 2.0F * darkest - brightest, 2.0F * brightest - darkest);
            const int2 behind = at - int2(0, row.way == 0 ? 1 : row.way);
            const float4 above = opens || metal::is_null_texture(laid) || !inside(behind) ? tone : laid.read(uint2(behind));
            const float4 pull = spread.clustering * (0.5F * ((place == 0U ? tone : beside) + above) - tone);
            const Rounding_step shown = rounded(wanted + width * (open ? draws : draws.xxxx) * step.way + pull);
            const bool covered = plates || source.a > 0.0F;
            const float onward = weighed(own, metal::min(ahead, uint(row.length) - 1U - place));
            passed[place] = covered ? safe_div(whole * coverage, onward + across) * (wanted - settled - shown.nearer) : float4(0.0F);
            const float4 finished = plates ? metal::select(shown.code, tone, tone <= 0.0F || tone >= 1.0F) : covered ? float4(shown.code.rgb * coverage, source.a) : source;
            metal::is_null_texture(output) ? void() : output.write(finished, uint2(at));
            metal::is_null_texture(laid) ? void() : laid.write(shown.nearer, uint2(at));
            return shown.nearer;
        };
        fold(places, float4(0.0F), [&](const uint place, const float4 beside) {
            const int2 at = placed(place);
            return inside(at) ? round_pixel(place, at, beside) : beside;
        });
        const float4 halved = opens ? 0.5F * mean() : float4(0.0F);
        each(places, [&](const uint place) {
            const int2 at = placed(place);
            inside(at) ? errors.write(stored(passed[place] - halved), uint2(at)) : void();
        });
    };
    inside(int2(0, row.row - origin.y)) ? diffuse() : void();
}

// --- [RANKING]

[[kernel, required_threads_per_threadgroup(imaging_noise_mask_limit_threads, 1, 1)]] void imaging_noise_mask_ranks(metal::texture2d<float, metal::access::read_write> state [[texture(0)]],
    constant imaging_noise_mask_pass& pass [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint simdgroup [[simdgroup_index_in_threadgroup]],
    const uint simdgroups [[simdgroups_per_threadgroup]]) {
    constant imaging_noise_mask& mask = pass.mask;
    threadgroup Void_candidates simd_candidates[imaging_noise_mask_limit_threads / least_lanes];
    threadgroup Void_candidates group_candidate;
    const uint3 extent(state.get_width(), state.get_height() / mask.frames, mask.frames);
    const uint frame_texels = extent.x * extent.y;
    const uint texels = frame_texels * extent.z;
    const uint lane_bits = sequence_depth(imaging_noise_mask_limit_threads);
    const uint frame_bits = metal::min(lane_bits, sequence_depth(extent.z));
    const uint spatial_bits = lane_bits - frame_bits;
    const uint column_bits = metal::min(spatial_bits, metal::subsat(spatial_bits + sequence_depth(extent.x), sequence_depth(extent.y)) / 2U);
    const uint3 divisions = uint3(1U) << uint3(column_bits, spatial_bits - column_bits, frame_bits);
    const uint3 tile_grid = metal::min(extent, divisions);
    const uint3 tile(lane % tile_grid.x, lane / tile_grid.x % tile_grid.y, lane / (tile_grid.x * tile_grid.y));
    const uint3 first = tile * extent / tile_grid;
    const uint3 tile_extent = (tile + 1U) * extent / tile_grid - first;
    constexpr uint padded_texels = 4U * uint(imaging_noise_mask_limit_texels);
    const Steps<padded_texels / uint(imaging_noise_mask_limit_threads)> tile_texels(tile.z < tile_grid.z ? tile_extent.x * tile_extent.y * tile_extent.z : 0U);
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
    const uint updates = uint(imaging_noise_mask_limit_visits) / texels - 1U;
    const Steps<imaging_noise_mask_limit_steps> steps(metal::min3(pass.steps, metal::subsat(texels, pass.first), updates));
    fold(steps, initial, [&](const uint step, const Void_candidates local_minimum) {
        const auto combine = [](const Void_candidates a, const Void_candidates b) { return a.sparsest(b); };
        const uint4 sites = group_reduced(local_minimum, Void_candidates::none(), simd_candidates, group_candidate, {simdgroup, simdgroups}, reduce_simdgroup, combine).sites;
        const auto density_exponent = [&](const float3 center, const float3 radius) __attribute__((always_inline)) {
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
        case imaging_noise_mask_domain_uniform:
            return level;
        case imaging_noise_mask_domain_triangular:
            return triangular_quantile(level);
        case imaging_noise_mask_domain_normal:
            return normal_quantile(level);
        case imaging_noise_mask_domain_disc:
            return float4(first.disc(), Sample_point{level.zw}.disc());
        case imaging_noise_mask_domain_hemisphere:
            return float4(first.hemisphere(), 0.0F);
        case imaging_noise_mask_domain_sphere:
            return float4(first.sphere(), 0.0F);
        }
    };
    output.write(quantile(), texel);
}
