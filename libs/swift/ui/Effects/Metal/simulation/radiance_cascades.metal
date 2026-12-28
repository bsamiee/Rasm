#include <metal_stdlib>

#include "graphics/effects/procedural.h"
#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/imaging/pixel_format.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool radiance_merges [[function_constant(0)]];
constant bool radiance_half_storage [[function_constant(1)]];

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto merge_segments(const float4 nearer, const float4 farther) -> float4 { return float4(nearer.rgb + nearer.a * farther.rgb, nearer.a * farther.a); }

static inline auto trace_segment(const metal::texture2d<float, metal::access::read> scene,
    const metal::texture2d<float, metal::access::read> occupied,
    const float2 origin,
    const float2 direction,
    const float extent,
    const float falloff,
    const float start) -> float4 {
    const uint2 size = texture_extent(scene);
    constexpr uint reduction = shader_radiance_reduction_bits;
    const uint mips = metal::is_null_texture(occupied) ? 0U : occupied.get_num_mip_levels();
    const Steps<1U + pyramid_tile_levels / reduction> scales((mips + reduction - 1U) / reduction);
    const float2 speed = metal::max(metal::abs(direction), 0x1p-24F);
    const float2 inverse = 1.0F / speed;
    const bool2 positive = direction > 0.0F;
    const bool2 moving = direction != 0.0F;
    const int2 step = metal::select(int2(-1), int2(1), positive);
    const float2 fraction = metal::fract(origin);
    const float2 crossings = metal::select(float2(FLT_MAX), metal::select(fraction, 1.0F - fraction, positive) * inverse, moving);

    struct Crossing {
        int2 cell;
        float2 next;
        float t;
        float4 ray;
    };

    const auto trace = [&](const uint, const Crossing held) {
        const int2 cell = held.cell;
        const float2 next = held.next;
        const float t = held.t;
        const float4 ray = held.ray;
        const float4 material = scene.read(uint2(cell));
        const float alpha = metal::saturate(material.a);
        const auto skip = [&](const uint index, const int) {
            const uint shift = (scales.count - index) * reduction;
            const float present = occupied.read(edge_texels, cell >> int(shift), int2(0), shift - reduction).r;
            return present == 0.0F ? int((1U << shift) - 1U) : 0;
        };
        const int mask = alpha == 0.0F ? fold(scales, 0, skip, [](const int found) { return found == 0; }) : 0;
        const int2 remaining = metal::select(cell, ~cell, positive) & mask;
        const float2 boundary = metal::fma(float2(remaining), inverse, next);
        const float end = metal::min3(boundary.x, boundary.y, extent);
        const float distance = end - t;
        const auto absorbed = [&] {
            const float extinction = alpha < 0x1p-10F ? alpha * (1.0F + alpha * (0.5F + alpha / 3.0F)) : -metal::log(1.0F - alpha);
            const float opacity = alpha == 1.0F ? 1.0F : -expm1(-extinction * distance);
            const auto emitted = [&] {
                const float total = extinction + falloff;
                const float integral = alpha == 1.0F ? 1.0F : -expm1(-total * distance) * (extinction / total);
                return integral * metal::fast::exp(-falloff * (start + t));
            };
            return merge_segments(ray, float4(material.rgb * ((falloff > 0.0F ? emitted() : opacity) / alpha), 1.0F - opacity));
        };
        const float4 merged = distance > 0.0F && alpha > 0.0F ? absorbed() : ray;
        const bool2 crossed = boundary <= metal::min(boundary.x, boundary.y);
        const auto inside_tile = [&] {
            const float2 cells = (end - next) * speed;
            return int2(metal::clamp(metal::floor(cells) + 1.0F, 0.0F, float2(remaining)));
        };
        const int2 traversed = mask == 0 ? int2(0) : inside_tile();
        const int2 advance = metal::select(int2(0), metal::select(traversed, remaining + 1, crossed), moving);
        return Crossing{cell + step * advance, next + float2(advance) * inverse, end, merged};
    };
    const auto active = [&](const Crossing held) { return held.t < extent && held.ray.a > 0.0001F && metal::all(uint2(held.cell) < size); };
    const float4 empty(0.0F, 0.0F, 0.0F, 1.0F);
    const bool inside = metal::all(origin >= 0.0F) && metal::all(origin < float2(size));
    return inside ? fold(Steps<2U * pixel_maximum_texture_side>(size.x + size.y), Crossing{int2(metal::floor(origin)), crossings, 0.0F, empty}, trace, active).ray : empty;
}

static inline auto cone_average(const metal::texture2d<float, metal::access::sample> atlas, const uint side, const uint first, const float2 uv) -> float4 {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    const float2 probes = float2(texture_extent(atlas) / side);
    const float2 within = metal::clamp(uv * probes, 0.5F, probes - 0.5F);
    const auto sample = [&](const uint ray) { return atlas.sample(linear, float2(ray % side, ray / side) * probes + within); };
    return 0.25F * (sample(first) + sample(first + 1U) + sample(first + 2U) + sample(first + 3U));
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel, required_threads_per_threadgroup(pyramid_tile_threads, pyramid_tile_threads, 1)]] void field_radiance_occupancy(
    const metal::array<metal::texture2d<float, metal::access::write>, pyramid_level_slots> levels [[texture(0)]],
    const metal::texture2d<float, metal::access::read> scene [[texture(pyramid_level_slots)]],
    coherent(device) device Pyramid_scratch* const scratch [[buffer(2)]],
    threadgroup pyramids::Tile_memory& memory [[threadgroup(0)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint2 position [[thread_position_in_threadgroup]]) {
    const pyramids::Tile tile{levels, memory, position, pyramids::Reduction::of(pyramid_reduction_greatest)};
    const auto filled = [](const float4 texel) { return float4(float(texel.a > 0.0F)); };
    pyramids::pyramid(tile, pyramids::texels(tile, scene, filled), texture_extent(scene), group, scratch);
}

[[kernel]] void field_radiance_trace(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> scene [[texture(1)]],
    metal::texture2d<float, metal::access::sample> upper [[texture(2)]],
    metal::texture2d<float, metal::access::read> occupied [[texture(3)]],
    constant uint& level [[buffer(0)]],
    constant float& base_interval [[buffer(1)]],
    constant float& falloff [[buffer(2)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const uint side = 2U << level;
    const uint2 probes = texture_extent(output) / side;
    const uint2 tile = gid / probes;
    const uint ray = tile.x + tile.y * side;
    const float2 direction = bearing((float(ray) + 0.5F) * (math_tau / float(side * side)));
    const float2 uv = shading::sample_position(gid % probes) / float2(probes);
    const float scale = float(1U << (2U * level));
    const float start = base_interval * (scale - 1.0F) / 3.0F;
    const float4 near = trace_segment(scene, occupied, uv * float2(texture_extent(scene)) + direction * start, direction, base_interval * scale, falloff, start);
    const auto merged = [&] { return merge_segments(near, cone_average(upper, side * 2U, 4U * ray, uv)); };
    const float4 result = is_function_constant_defined(radiance_merges) && radiance_merges && near.a > 0.0F ? merged() : near;
    constexpr float maximum_half = float(HALF_MAX);
    output.write(is_function_constant_defined(radiance_half_storage) && radiance_half_storage ? float4(metal::clamp(result.rgb, -maximum_half, maximum_half), result.a) : result, gid);
}

[[kernel]] void field_radiance_resolve(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::sample> base [[texture(1)]], const uint2 gid [[thread_position_in_grid]]) {
    const float2 uv = shading::sample_position(gid) / float2(texture_extent(output));
    const float4 radiance = cone_average(base, 2U, 0U, uv);
    output.write(float4(radiance.rgb, 1.0F - radiance.a), gid);
}
