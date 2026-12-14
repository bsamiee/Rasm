#include <metal_stdlib>

#include "graphics/effects/finishing.h"
#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/perceptual.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr metal::sampler distribution_edge(metal::coord::pixel, metal::address::clamp_to_edge);
constexpr metal::sampler distribution_uv(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
constexpr constant float match_span = 1.25F;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STIPPLE]

static inline auto pixel_index(const uint2 at, const uint width) -> uint { return at.x + width * at.y; }

static inline auto weighted_sum(device metal::atomic_uint* const words, const uint term) -> uint {
    const uint previous = metal::atomic_fetch_add_explicit(words, term, metal::memory_order_relaxed);
    return previous > UINT_MAX - term ? metal::atomic_fetch_add_explicit(words + 1, 1U, metal::memory_order_relaxed) : 0U;
}

static inline auto accumulated(const device uint* const words) -> float { return float(words[0]) + 0x1p32F * float(words[1]); }

static inline auto darkness(const float4 color) -> float { return color.a * (1.0F - metal::saturate(straight_luma(color))); }

// --- [COLOR_MATCH]

static inline auto match_lookup(const metal::texture3d<float> table, const float3 color) -> float3 {
    const float side = float(table.get_width());
    return table.sample(distribution_uv, (metal::saturate(color) * (side - 1.0F) + 0.5F) / side).rgb;
}

static inline auto match_axis(constant shader_color_match& record) -> float3 {
    const float2 random = unit_draws(pcg(uint3(record.seed, record.round, 193U))).xy;
    const float height = 2.0F * random.x - 1.0F;
    return float3(metal::sqrt(1.0F - height * height) * bearing(2.0F * M_PI_F * random.y), height);
}

static inline auto match_coordinate(const float projection) -> float { return metal::saturate(0.5F + 0.5F * (projection / match_span)); }

static inline auto match_projection(const float coordinate) -> float { return (2.0F * coordinate - 1.0F) * match_span; }

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [STIPPLE]

[[kernel]] void stipple_initialize(device float2* const seeds [[buffer(0)]], constant shader_stipple& record [[buffer(1)]], const uint id [[thread_position_in_grid]]) {
    const uint2 cell(id % record.grid.x, id / record.grid.x);
    const float2 draw = unit_draws(pcg(uint3(id, record.seed, 753U))).xy;
    const uint2 first = cell * record.image / record.grid;
    const uint2 last = (cell + 1U) * record.image / record.grid;
    seeds[id] = float2(first) + (0.15F + draw * 0.7F) * float2(last - first);
}

[[kernel]] void stipple_stamp(device metal::atomic_uint* const grid [[buffer(0)]],
    const device float2* const seeds [[buffer(1)]],
    constant shader_stipple& record [[buffer(2)]],
    const uint id [[thread_position_in_grid]]) {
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
    const uint2 id [[thread_position_in_grid]]) {
    const short2 nearest = cells.read(id).xy;
    const uint owner = grid[pixel_index(uint2(metal::max(nearest, short2(0))), cells.get_width())];
    const uint weight = owner != UINT_MAX && nearest.x >= 0 ? uint(metal::round(darkness(source.read(id)) * 255.0F)) : 0U;
    const auto deposited = [&] {
        device metal::atomic_uint* const moment = sums + owner * 6U;
        return weighted_sum(moment, weight * id.x) | weighted_sum(moment + 2U, weight * id.y) | weighted_sum(moment + 4U, weight);
    };
    static_cast<void>(weight > 0U ? deposited() : 0U);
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
        const auto available = [&](const auto& self, const uint step) -> float2 {
            const uint ring = (phase + step) % 8U;
            const int cell = int(ring + ring / 4U);
            const uint2 next = uint2(int2(pixel) + int2(cell % 3 - 1, cell / 3 - 1));
            const bool free = metal::all(next < record.image) && grid[pixel_index(next, record.image.x)] == UINT_MAX;
            return free ? float2(next) + 0.5F : step < 7U ? self(self, step + 1U) : previous;
        };
        return available(available, 0U);
    };
    seeds[id] = total > 0.0F ? metal::mix(previous, center, 0.85F) : grid[here] != id ? displaced() : previous;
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
            const float amount = metal::sqrt(darkness(source.read(pixel)));
            const float radius = metal::mix(record.radius.x, record.radius.y, amount);
            const float distance = metal::length(point - seeds[owner]);
            return (1.0F - metal::smoothstep(metal::max(0.0F, radius - 0.5F), radius + 0.5F, distance)) * metal::smoothstep(0.0F, 0.12F, amount);
        };
        return owner != UINT_MAX && nearest.x >= 0 ? dot() : 0.0F;
    };
    const int reach = metal::max(1, int(metal::ceil(record.radius.y)));
    const auto visit = [&](const int2 offset) { return coverage(cells.read(distribution_edge, int2(id), offset).xy); };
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
    const float3 axis = match_axis(record);
    const float2 uv = (float2(id) + unit_draws(pcg(uint3(id, record.seed))).xy) / float2(record.samples);
    const float4 standard = unpremultiply(source.sample(distribution_uv, uv));
    const float4 target = unpremultiply(reference.sample(distribution_uv, uv));
    const auto deposit = [&](const float4 sample, const uint start) {
        const float value = match_coordinate(metal::dot(rgb_to_oklab(sample.rgb), axis));
        const uint bin = metal::min(record.bins - 1U, uint(value * float(record.bins)));
        static_cast<void>(metal::atomic_fetch_add_explicit(histogram + start + bin, uint(metal::round(metal::saturate(sample.a) * 255.0F)), metal::memory_order_relaxed));
    };
    deposit(float4(match_lookup(table, standard.rgb), standard.a), 0U);
    deposit(target, record.bins);
}

[[kernel]] void match_accumulate(device uint* const histograms [[buffer(0)]], constant shader_color_match& record [[buffer(1)]], const uint id [[thread_position_in_grid]]) {
    device uint* const cumulative = histograms + id * record.bins;
    const auto accumulate = [&](const auto& self, const uint before, const uint bin) -> uint {
        const uint through = before + cumulative[bin];
        cumulative[bin] = through;
        return bin + 1U < record.bins ? self(self, through, bin + 1U) : through;
    };
    static_cast<void>(accumulate(accumulate, 0U, 0U));
}

[[kernel]] void match_curve(metal::texture2d<float, metal::access::write> output [[texture(0)]], const device uint* const standard [[buffer(0)]], const uint id [[thread_position_in_grid]]) {
    const uint bins = output.get_width();
    const device uint* const reference = standard + bins;
    const float2 totals(standard[bins - 1U], reference[bins - 1U]);
    const float original = (float(id) + 0.5F) / float(bins);
    const auto quantile = [&] {
        const float held = float(id > 0U ? standard[id - 1U] : 0U) + float(standard[id]);
        const float target = metal::saturate(0.5F * held / totals.x) * totals.y;
        const uint bin = partition_point(0U, bins - 1U, [&](const uint at) { return reference[at] == 0U || float(reference[at]) < target; });
        const float before = float(bin > 0U ? reference[bin - 1U] : 0U);
        return (float(bin) + metal::saturate((target - before) / (float(reference[bin]) - before))) / float(bins);
    };
    const float recovered = metal::all(totals > 0.0F) ? quantile() : original;
    output.write(float4(match_projection(recovered - original + 0.5F)), uint2(id, 0U));
}

[[kernel]] void match_remap(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    metal::texture3d<float, metal::access::read> current [[texture(1)]],
    metal::texture2d<float> curve [[texture(2)]],
    constant shader_color_match& record [[buffer(0)]],
    const uint3 id [[thread_position_in_grid]]) {
    const float3 axis = match_axis(record);
    const float3 lab = rgb_to_oklab(current.read(id).rgb);
    const float correction = curve.sample(distribution_uv, float2(match_coordinate(metal::dot(lab, axis)), 0.5F)).r;
    output.write(float4(oklab_to_rgb(lab + 0.75F * correction * axis), 1.0F), id);
}

[[kernel]] void match_smooth(
    metal::texture3d<float, metal::access::write> output [[texture(0)]], metal::texture3d<float, metal::access::read> current [[texture(1)]], const uint3 id [[thread_position_in_grid]]) {
    const int last = int(output.get_width()) - 1;
    const float scale = 1.0F / float(last);
    const auto correction = [&](const int3 offset) {
        const uint3 node = uint3(metal::clamp(int3(id) + offset, 0, last));
        return current.read(node).rgb - float3(node) * scale;
    };
    const auto axis = [&](const int3 step) { return correction(step) + correction(-step); };
    const float3 smooth = correction(int3(0)) * 0.5F + (axis(int3(1, 0, 0)) + axis(int3(0, 1, 0)) + axis(int3(0, 0, 1))) / 12.0F;
    output.write(float4(float3(id) * scale + smooth, 1.0F), id);
}

[[kernel]] void match_apply(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture3d<float> table [[texture(2)]],
    metal::texture2d<float, metal::access::read> protection [[texture(3)]],
    constant float& strength [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    const float4 source = input.read(id);
    const float weight = metal::is_null_texture(protection) ? strength : strength * (1.0F - metal::saturate(protection.read(id).r));
    const float3 domain = metal::saturate(unpremultiply(source).rgb);
    output.write(float4(source.rgb + source.a * weight * (metal::saturate(match_lookup(table, domain)) - domain), source.a), id);
}
