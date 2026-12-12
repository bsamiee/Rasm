#include "../viewport/viewport.h"
#include "graphics/imaging/color/luts.h"
#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/perceptual.h"

using namespace metal;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr sampler distribution_edge(coord::pixel, address::clamp_to_edge);
constexpr sampler distribution_uv(coord::normalized, address::clamp_to_edge, filter::linear);
constexpr constant float match_span = 1.25F;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STIPPLE]

static inline auto pixel_index(const uint2 at, const uint width) -> uint { return at.x + width * at.y; }

static inline auto weighted_sum(device atomic_uint* const words, const uint term) -> void {
    const uint previous = atomic_fetch_add_explicit(words, term, memory_order_relaxed);
    static_cast<void>(atomic_fetch_add_explicit(words + 1, uint(previous > UINT_MAX - term), memory_order_relaxed));
}

static inline auto accumulated(const device atomic_uint* const words) -> float {
    return float(atomic_load_explicit(words, memory_order_relaxed)) + 0x1p32F * float(atomic_load_explicit(words + 1, memory_order_relaxed));
}

static inline auto darkness(const float4 color) -> float { return color.a * (1.0F - saturate(rec709_luma(unpremultiply(color).rgb))); }

// --- [COLOR_MATCH]

static inline auto cube_lattice(const uint2 packed, const uint side) -> uint3 { return uint3(packed.x, packed.y % side, packed.y / side); }

static inline auto packed_lattice(const uint3 rgb, const uint side) -> uint2 { return uint2(rgb.x, rgb.y + rgb.z * side); }

static inline auto match_lookup(const metal::texture2d<float, metal::access::read> table, const float3 color) -> float3 {
    return cube_applied(color, {lut_interpolation_code_trilinear, table.get_width(), packed_float3(0.0F), packed_float3(1.0F), table});
}

static inline auto match_axis(const uint round, const uint seed) -> float3 {
    const float2 random = unit_draws(pcg(uint3(seed, round, 193U))).xy;
    const float height = 2.0F * random.x - 1.0F;
    const float radius = sqrt(1.0F - height * height);
    return float3(radius * bearing(2.0F * M_PI_F * random.y), height);
}

static inline auto match_coordinate(const float projection) -> float { return saturate(0.5F + 0.5F * (projection / match_span)); }

static inline auto match_projection(const float coordinate) -> float { return (2.0F * coordinate - 1.0F) * match_span; }

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [STIPPLE]

[[kernel]] void finishing_stipple_initialize(
    device float2* const seeds [[buffer(0)]], const device uint& initialized [[buffer(1)]], const constant uint4* const settings [[buffer(2)]], const uint id [[thread_position_in_grid]]) {
    const uint4 image = settings[0];
    const uint2 grid = settings[1].xy;
    const auto fresh = [&] {
        const uint2 cell(id % grid.x, id / grid.x);
        const float2 draw = unit_draws(pcg(uint3(id, image.w, 753U))).xy;
        const uint2 first = cell * image.xy / grid;
        const uint2 last = (cell + 1U) * image.xy / grid;
        return float2(first) + (0.15F + draw * 0.7F) * float2(last - first);
    };
    seeds[id] = initialized == 0U ? fresh() : seeds[id];
}

[[kernel]] void finishing_stipple_clear_grid(device atomic_uint* const grid [[buffer(0)]], uint id [[thread_position_in_grid]]) { atomic_store_explicit(grid + id, UINT_MAX, memory_order_relaxed); }

[[kernel]] void finishing_stipple_stamp(
    device atomic_uint* const grid [[buffer(0)]], const device float2* const seeds [[buffer(1)]], const constant uint4* const settings [[buffer(2)]], const uint id [[thread_position_in_grid]]) {
    const uint4 image = settings[0];
    const uint2 pixel = min(uint2(seeds[id]), image.xy - 1U);
    static_cast<void>(atomic_fetch_min_explicit(grid + pixel_index(pixel, image.x), id, memory_order_relaxed));
}

[[kernel]] void finishing_stipple_cells(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], const device atomic_uint* const grid [[buffer(0)]], const uint2 id [[thread_position_in_grid]]) {
    const uint index = atomic_load_explicit(grid + pixel_index(id, output.get_width()), memory_order_relaxed);
    output.write(float4(index == UINT_MAX ? float2(-1.0F) : float2(id), -1.0F, -1.0F), id);
}

[[kernel]] void finishing_stipple_clear_sums(device atomic_uint* const sums [[buffer(0)]], const uint id [[thread_position_in_grid]]) { atomic_store_explicit(sums + id, 0U, memory_order_relaxed); }

[[kernel]] void finishing_stipple_measure(metal::texture2d<float, metal::access::read> source [[texture(0)]],
    metal::texture2d<float, metal::access::read> cells [[texture(1)]],
    const device atomic_uint* const grid [[buffer(0)]],
    device atomic_uint* const sums [[buffer(1)]],
    const uint2 id [[thread_position_in_grid]]) {
    const float2 nearest = cells.read(id).xy;
    const uint owner = atomic_load_explicit(grid + pixel_index(uint2(max(nearest, 0.0F)), cells.get_width()), memory_order_relaxed);
    const uint weight = owner != UINT_MAX && nearest.x >= 0.0F ? uint(round(darkness(source.read(id)) * 255.0F)) : 0U;
    const auto deposit = [&] {
        device atomic_uint* const moment = sums + owner * 6U;
        weighted_sum(moment, weight * id.x);
        weighted_sum(moment + 2U, weight * id.y);
        weighted_sum(moment + 4U, weight);
    };
    weight > 0U ? deposit() : static_cast<void>(0);
}

[[kernel]] void finishing_stipple_centroid(device float2* const seeds [[buffer(0)]],
    const device atomic_uint* const sums [[buffer(1)]],
    const device atomic_uint* const grid [[buffer(2)]],
    const constant uint4* const settings [[buffer(3)]],
    const uint id [[thread_position_in_grid]]) {
    const device atomic_uint* const moment = sums + id * 6U;
    const float total = accumulated(moment + 4U);
    const float2 previous = seeds[id];
    const float2 center = float2(accumulated(moment), accumulated(moment + 2U)) / max(total, 1.0F) + 0.5F;
    const uint2 extent = settings[0].xy;
    const uint2 pixel = uint2(previous);
    const bool collided = atomic_load_explicit(grid + pixel_index(pixel, extent.x), memory_order_relaxed) != id;
    const auto displaced = [&] {
        const uint phase = pcg(uint3(id, pixel_index(pixel, extent.x), settings[0].w)).x & 7U;
        const auto available = [&](const auto& self, const uint step) -> float2 {
            const uint ring = (phase + step) % 8U;
            const int cell = int(ring + ring / 4U);
            const uint2 next = uint2(int2(pixel) + int2(cell % 3 - 1, cell / 3 - 1));
            const bool free = all(next < extent) && atomic_load_explicit(grid + pixel_index(next, extent.x), memory_order_relaxed) == UINT_MAX;
            return free ? float2(next) + 0.5F : step < 7U ? self(self, step + 1U) : previous;
        };
        return available(available, 0U);
    };
    seeds[id] = total > 0.0F ? mix(previous, center, 0.85F) : collided ? displaced() : previous;
}

[[kernel]] void finishing_stipple_dots(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> cells [[texture(2)]],
    const device atomic_uint* const grid [[buffer(0)]],
    const device float2* const seeds [[buffer(1)]],
    const constant float4* const style [[buffer(2)]],
    const uint2 id [[thread_position_in_grid]]) {
    const float2 point = viewport::sample_position(id);
    const auto coverage = [&](const float2 nearest) {
        const uint2 pixel = uint2(max(nearest, 0.0F));
        const uint owner = atomic_load_explicit(grid + pixel_index(pixel, cells.get_width()), memory_order_relaxed);
        const auto dot = [&] {
            const float amount = sqrt(darkness(source.read(pixel)));
            const float radius = mix(style[0].x, style[0].y, amount);
            const float distance = length(point - seeds[owner]);
            return (1.0F - smoothstep(max(0.0F, radius - 0.5F), radius + 0.5F, distance)) * smoothstep(0.0F, 0.12F, amount);
        };
        return owner != UINT_MAX && nearest.x >= 0.0F ? dot() : 0.0F;
    };
    const int reach = max(1, int(ceil(style[0].y)));
    const auto visit = [&](const int2 offset) { return coverage(cells.read(distribution_edge, int2(id), offset).xy); };
    const float center = coverage(cells.read(id).xy);
    const float x = max(visit(int2(-reach, 0)), visit(int2(reach, 0)));
    const float y = max(visit(int2(0, -reach)), visit(int2(0, reach)));
    output.write(mix(style[2], style[1], max3(center, x, y)) * source.read(id).a, id);
}

// --- [COLOR_MATCH]

[[kernel]] void finishing_match_identity(metal::texture2d<float, metal::access::write> output [[texture(0)]], const uint2 id [[thread_position_in_grid]]) {
    const uint side = output.get_width();
    output.write(float4(float3(cube_lattice(id, side)) / float(side - 1U), 1.0F), id);
}

[[kernel]] void finishing_match_clear(device atomic_uint* const histogram [[buffer(0)]], const uint id [[thread_position_in_grid]]) { atomic_store_explicit(histogram + id, 0U, memory_order_relaxed); }

[[kernel]] void finishing_match_sample(texture2d<float, access::sample> source [[texture(0)]],
    texture2d<float, access::sample> reference [[texture(1)]],
    metal::texture2d<float, metal::access::read> table [[texture(2)]],
    device atomic_uint* const histogram [[buffer(0)]],
    const constant uint4* const words [[buffer(1)]],
    const uint2 id [[thread_position_in_grid]]) {
    const uint4 settings = words[0];
    const uint match_bins = words[1].x;
    const float3 axis = match_axis(settings.z, settings.w);
    const float2 uv = (float2(id) + unit_draws(pcg(uint3(id, settings.w))).xy) / float2(settings.xy);
    const float4 standard = unpremultiply(source.sample(distribution_uv, uv));
    const float4 target = unpremultiply(reference.sample(distribution_uv, uv));
    const auto deposit = [&](const float4 sample, const uint start) {
        const float value = match_coordinate(dot(rgb_to_oklab(sample.rgb), axis));
        const uint bin = min(match_bins - 1U, uint(value * float(match_bins)));
        static_cast<void>(atomic_fetch_add_explicit(histogram + start + bin, uint(round(saturate(sample.a) * 255.0F)), memory_order_relaxed));
    };
    deposit(float4(match_lookup(table, standard.rgb), standard.a), 0U);
    deposit(target, match_bins);
}

[[kernel]] void finishing_match_curve(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], const device atomic_uint* const histogram [[buffer(0)]], const uint id [[thread_position_in_grid]]) {
    const uint match_bins = output.get_width();
    const auto totals = [&](const auto& self, const uint3 held, const uint i) -> uint3 {
        const uint standard = atomic_load_explicit(histogram + i, memory_order_relaxed);
        const uint reference = atomic_load_explicit(histogram + match_bins + i, memory_order_relaxed);
        const uint3 next = held + uint3(standard, reference, i < id ? 2U * standard : (i == id ? standard : 0U));
        return i + 1U < match_bins ? self(self, next, i + 1U) : next;
    };
    const uint3 sum = totals(totals, uint3(0U), 0U);
    const auto quantile = [&] {
        const float target = float(sum.y) * (0.5F * float(sum.z) / float(sum.x));
        const auto seek = [&](const auto& self, const uint before, const uint i) -> float {
            const uint votes = atomic_load_explicit(histogram + match_bins + i, memory_order_relaxed);
            const uint through = before + votes;
            return votes > 0U && float(through) >= target ? float(i) + saturate((target - float(before)) / float(votes)) : i + 1U < match_bins ? self(self, through, i + 1U) : float(match_bins);
        };
        return seek(seek, 0U, 0U) / float(match_bins);
    };
    const float original = (float(id) + 0.5F) / float(match_bins);
    const float recovered = sum.x > 0U && sum.y > 0U ? quantile() : original;
    output.write(float4(match_projection(recovered - original + 0.5F)), uint2(id, 0U));
}

[[kernel]] void finishing_match_remap(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> current [[texture(1)]],
    texture2d<float, access::sample> curve [[texture(2)]],
    const constant uint4& settings [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    const float3 axis = match_axis(settings.z, settings.w);
    const float3 lab = rgb_to_oklab(current.read(id).rgb);
    const float coordinate = match_coordinate(dot(lab, axis));
    const float correction = curve.sample(distribution_uv, float2(coordinate, 0.5F)).r;
    const float3 mapped = oklab_to_rgb(lab + 0.75F * correction * axis);
    output.write(float4(mapped, 1.0F), id);
}

[[kernel]] void finishing_match_smooth(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> current [[texture(1)]], const uint2 id [[thread_position_in_grid]]) {
    const uint size = output.get_width();
    const int3 corner = int3(cube_lattice(id, size));
    const float scale = 1.0F / float(size - 1U);
    const auto correction = [&](const int3 offset) {
        const uint3 node = uint3(clamp(corner + offset, 0, int(size) - 1));
        return current.read(packed_lattice(node, size)).rgb - float3(node) * scale;
    };
    const auto axis = [&](const int3 i) { return correction(i) + correction(-i); };
    const float3 smooth = correction(int3(0)) * 0.5F + (axis(int3(1, 0, 0)) + axis(int3(0, 1, 0)) + axis(int3(0, 0, 1))) / 12.0F;
    output.write(float4(float3(corner) * scale + smooth, 1.0F), id);
}

[[kernel]] void finishing_match_apply(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> table [[texture(2)]],
    metal::texture2d<float, metal::access::read> mask [[texture(3)]],
    const constant float4& settings [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    const float4 source = input.read(id);
    const float3 rgb = unpremultiply(source).rgb;
    const float weight = settings.x * (settings.y > 0.0F ? 1.0F - saturate(mask.read(id).r) : 1.0F);
    const float3 domain = saturate(rgb);
    const float3 adjusted = clamp(match_lookup(table, domain), 0.0F, 1.0F);
    output.write(float4(source.rgb + source.a * weight * (adjusted - domain), source.a), id);
}
