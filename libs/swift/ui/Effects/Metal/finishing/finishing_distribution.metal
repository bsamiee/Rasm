#include <metal_stdlib>

#include "graphics/effects/color_match.h"
#include "graphics/effects/finishing.h"
#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr metal::sampler distribution_edge(metal::coord::pixel, metal::address::clamp_to_edge);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STIPPLE]

static inline auto pixel_index(const uint2 at, const uint width) -> uint { return at.x + width * at.y; }

static inline auto weighted_sum(device metal::atomic_uint* const words, const uint term) -> uint {
    const uint previous = metal::atomic_fetch_add_explicit(words, term, metal::memory_order_relaxed);
    return previous > UINT_MAX - term ? metal::atomic_fetch_add_explicit(words + 1, 1U, metal::memory_order_relaxed) : 0U;
}

static inline auto accumulated(const device uint* const words) -> float { return float(words[0]) + 0x1p32F * float(words[1]); }

static inline auto darkness(const float4 color, const float power) -> float {
    const float tone = 1.0F - metal::saturate(straight_luma(color));
    return metal::saturate(color.a) * (power == 1.0F ? tone : metal::fast::powr(tone, power));
}

// --- [COLOR_MATCH]

static inline auto match_lookup(const metal::texture3d<float> table, const float3 color) -> float3 {
    const float side = float(table.get_width());
    return table.sample(color_match::linear, (metal::saturate(color) * (side - 1.0F) + 0.5F) / side).rgb;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [STIPPLE]

[[kernel]] void stipple_initialize(device float2* const seeds [[buffer(0)]], constant shader_stipple& record [[buffer(1)]], const uint id [[thread_position_in_grid]]) {
    const uint2 cell(id % record.grid.x, id / record.grid.x);
    const float2 draw = unit_draws(pcg(uint3(id, record.seed, 753U))).xy;
    const uint2 first = cell * record.image / record.grid;
    const uint2 last = (cell + 1U) * record.image / record.grid;
    seeds[id] = float2(first) + metal::mix(float2(0.5F), draw, record.jitter) * float2(last - first);
}

[[kernel]] void stipple_stamp(
    device metal::atomic_uint* const grid [[buffer(0)]], const device float2* const seeds [[buffer(1)]], constant shader_stipple& record [[buffer(2)]], const uint id [[thread_position_in_grid]]) {
    const uint2 pixel = metal::min(uint2(seeds[id]), record.image - 1U);
    static_cast<void>(metal::atomic_fetch_min_explicit(grid + pixel_index(pixel, record.image.x), id, metal::memory_order_relaxed));
}

[[kernel]] void stipple_cells(metal::texture2d<short, metal::access::write> output [[texture(0)]], const device uint* const grid [[buffer(0)]], const uint2 id [[thread_position_in_grid]]) {
    output.write(short4(grid[pixel_index(id, output.get_width())] == UINT_MAX ? short2(-1) : short2(id), -1, -1), id);
}

[[kernel]] void stipple_measure(metal::texture2d<float, metal::access::read> source [[texture(0)]],
    metal::texture2d<short, metal::access::read> cells [[texture(1)]],
    const device uint* const grid [[buffer(0)]],
    device metal::atomic_uint* const sums [[buffer(1)]],
    constant shader_stipple& record [[buffer(2)]],
    const uint2 id [[thread_position_in_grid]]) {
    const short2 nearest = cells.read(id).xy;
    const uint owner = grid[pixel_index(uint2(metal::max(nearest, short2(0))), cells.get_width())];
    const uint weight = owner != UINT_MAX && nearest.x >= 0 ? color_match::weight(darkness(source.read(id), record.density_power)) : 0U;
    const uint first_owner = metal::simd_broadcast_first(owner);
    const bool uniform = metal::simd_all(owner == first_owner);
    const auto deposit = [&](const uint target, const uint mx, const uint my, const uint w) {
        device metal::atomic_uint* const moment = sums + target * 6U;
        return weighted_sum(moment, mx) | weighted_sum(moment + 2U, my) | weighted_sum(moment + 4U, w);
    };
    const auto coalesced = [&] {
        const uint mx = metal::simd_sum(weight * id.x);
        const uint my = metal::simd_sum(weight * id.y);
        const uint w = metal::simd_sum(weight);
        return metal::simd_is_first() && w > 0U ? deposit(first_owner, mx, my, w) : 0U;
    };
    const auto scattered = [&] { return weight > 0U ? deposit(owner, weight * id.x, weight * id.y, weight) : 0U; };
    static_cast<void>(uniform ? coalesced() : scattered());
}

[[kernel]] void stipple_centroid(device float2* const seeds [[buffer(0)]],
    const device uint* const sums [[buffer(1)]],
    const device uint* const grid [[buffer(2)]],
    constant shader_stipple& record [[buffer(3)]],
    const uint id [[thread_position_in_grid]]) {
    const device uint* const moment = sums + id * 6U;
    const float total = accumulated(moment + 4U);
    const float2 previous = seeds[id];
    const float2 center = float2(accumulated(moment), accumulated(moment + 2U)) / metal::max(total, 1.0F) + 0.5F;
    const uint2 pixel = uint2(previous);
    const uint here = pixel_index(pixel, record.image.x);
    const auto displaced = [&] {
        const uint phase = pcg(uint3(id, here, record.seed)).x & 7U;
        return fold(
            0U,
            8U,
            1U,
            previous,
            [&](const uint step, const float2 held) {
                const uint ring = (phase + step) % 8U;
                const int cell = int(ring + ring / 4U);
                const uint2 next = uint2(int2(pixel) + int2(cell % 3 - 1, cell / 3 - 1));
                const bool free = metal::all(next < record.image) && grid[pixel_index(next, record.image.x)] == UINT_MAX;
                return free ? float2(next) + 0.5F : held;
            },
            [&](const float2 held) { return metal::all(held == previous); });
    };
    seeds[id] = total > 0.0F ? metal::mix(previous, center, record.relaxation) : grid[here] != id ? displaced() : previous;
}

[[kernel]] void stipple_dots(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<short, metal::access::read> cells [[texture(2)]],
    const device uint* const grid [[buffer(0)]],
    const device float2* const seeds [[buffer(1)]],
    constant shader_stipple& record [[buffer(2)]],
    const uint2 id [[thread_position_in_grid]]) {
    const float2 point = float2(id) + 0.5F;
    const auto coverage = [&](const short2 nearest) {
        const uint2 pixel = uint2(metal::max(nearest, short2(0)));
        const uint owner = grid[pixel_index(pixel, cells.get_width())];
        const auto dot = [&] {
            const float amount = metal::fast::sqrt(darkness(source.read(pixel), record.density_power));
            const float radius = metal::mix(record.radius.x, record.radius.y, amount);
            const float distance = metal::fast::length(point - seeds[owner]);
            const float opacity = record.faint_dot_threshold > 0.0F ? metal::smoothstep(0.0F, record.faint_dot_threshold, amount) : float(amount > 0.0F);
            return (1.0F - metal::smoothstep(metal::max(0.0F, radius - 0.5F), radius + 0.5F, distance)) * opacity;
        };
        return owner != UINT_MAX && nearest.x >= 0 ? dot() : 0.0F;
    };
    const int reach = metal::max(1, int(metal::ceil(record.radius.y)));
    const auto visit = [&](const int2 offset) { return coverage(cells.read(distribution_edge, int2(id) + offset).xy); };
    const float center = coverage(cells.read(id).xy);
    const float x = metal::max(visit(int2(-reach, 0)), visit(int2(reach, 0)));
    const float y = metal::max(visit(int2(0, -reach)), visit(int2(0, reach)));
    output.write(metal::mix(record.paper, record.ink, metal::max3(center, x, y)) * source.read(id).a, id);
}

// --- [COLOR_MATCH]

[[kernel]] void match_identity(metal::texture3d<float, metal::access::write> output [[texture(0)]], const uint3 id [[thread_position_in_grid]]) {
    output.write(float4(float3(id) / float(output.get_width() - 1U), 1.0F), id);
}

[[kernel]] void match_sample(metal::texture2d<float> source [[texture(0)]],
    metal::texture2d<float> reference [[texture(1)]],
    metal::texture3d<float> table [[texture(2)]],
    device metal::atomic_uint* const histogram [[buffer(0)]],
    constant shader_color_match& record [[buffer(1)]],
    const uint2 id [[thread_position_in_grid]]) {
    const float3 axis = color_match::axis(record.round, record.seed);
    const float2 uv = color_match::sample_point(id, record.samples, record.seed);
    const auto deposit = [&](const float4 sample, const uint start) {
        const uint bin = color_match::bin_of(sample.rgb, axis, record.bins);
        static_cast<void>(metal::atomic_fetch_add_explicit(histogram + start + bin, color_match::weight(sample.a), metal::memory_order_relaxed));
    };
    deposit(color_match::sampled(uv, source, [&](const float3 rgb) { return match_lookup(table, rgb); }), 0U);
    deposit(color_match::sampled(uv, reference, [](const float3 rgb) { return rgb; }), record.bins);
}

[[kernel]] void match_accumulate(device uint* const histograms [[buffer(0)]],
    constant shader_color_match& record [[buffer(1)]],
    const uint id [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]],
    const uint width [[threads_per_simdgroup]]) {
    device uint* const cumulative = histograms + id * record.bins;
    const auto accumulate = [&](const uint offset, const uint before) __attribute__((always_inline)) -> uint {
        const uint bin = offset + lane;
        const bool valid = bin < record.bins;
        const uint value = valid ? cumulative[bin] : 0U;
        const uint through = before + metal::simd_prefix_inclusive_sum(value);
        static_cast<void>(valid ? (cumulative[bin] = through) : 0U);
        return before + metal::simd_sum(value);
    };
    static_cast<void>(fold(0U, record.bins, width, 0U, accumulate));
}

[[kernel]] void match_curve(metal::texture2d<float, metal::access::write> output [[texture(0)]], const device uint* const standard [[buffer(0)]], const uint id [[thread_position_in_grid]]) {
    const uint bins = output.get_width();
    const auto cumulative = [&](const uint bin) { return float2(standard[bin], standard[bins + bin]); };
    output.write(float4(color_match::correction(id, bins, cumulative)), uint2(id, 0U));
}

[[kernel]] void match_remap(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    metal::texture3d<float, metal::access::read> current [[texture(1)]],
    metal::texture2d<float> curve [[texture(2)]],
    constant shader_color_match& record [[buffer(0)]],
    const uint3 id [[thread_position_in_grid]]) {
    output.write(float4(color_match::remapped(current.read(id).rgb, color_match::axis(record.round, record.seed), curve, record.adaptation), 1.0F), id);
}

[[kernel]] void match_smooth(
    metal::texture3d<float, metal::access::write> output [[texture(0)]], metal::texture3d<float, metal::access::read> current [[texture(1)]], const uint3 id [[thread_position_in_grid]]) {
    const float3 color = color_match::smoothed(id, int(output.get_width()) - 1, [&](const uint3 node) { return current.read(node).rgb; });
    output.write(float4(color, 1.0F), id);
}

[[kernel]] void match_apply(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture3d<float> table [[texture(2)]],
    metal::texture2d<float, metal::access::read> protection [[texture(3)]],
    constant float& strength [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    const float weight = metal::is_null_texture(protection) ? strength : strength * (1.0F - metal::saturate(protection.read(id).r));
    output.write(color_match::applied(input.read(id), weight, [&](const float3 rgb) { return match_lookup(table, rgb); }), id);
}
