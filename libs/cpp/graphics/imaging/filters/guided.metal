#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "guided.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler linear_clamp(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);

constant bool guided_scalar [[function_constant(imaging_guided_constant_scalar)]];
constant bool guided_colored [[function_constant(imaging_guided_constant_colored)]];
constant bool guided_column [[function_constant(imaging_guided_constant_column)]];
constant bool guided_fitted [[function_constant(imaging_guided_constant_fitted)]];

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto packed(const thread guided::Moments& held, const uint slice) -> float4 {
    const float4 single(held.joint[0].x, held.joint[1].x, held.joint[2].x, held.joint[3].x);
    const float4 wide[] = {held.joint[0], held.joint[1], held.joint[2], held.joint[3], held.level, float4(held.squares, 0.0F), float4(held.products, 0.0F)};
    const float4 narrow[] = {held.joint[0], held.joint[3], float4(held.level.x, held.squares.x, held.level.w, 0.0F)};
    const float4 flat[] = {float4(single.x, single.w, held.level.x, held.squares.x), float4(held.level.w)};
    return guided_colored ? (guided_scalar ? (slice == 0U ? single : wide[slice + 3U]) : wide[slice]) : guided_scalar ? flat[slice] : narrow[slice];
}

template <typename Slice>
[[gnu::always_inline]] inline auto unpacked(const Slice slice) -> guided::Moments {
    const auto repeated = [](const float4 lanes) { return metal::float4x4(float4(lanes.x), float4(lanes.y), float4(lanes.z), float4(lanes.w)); };
    const auto wide = [&] { return guided::Moments{metal::float4x4(slice(0U), slice(1U), slice(2U), slice(3U)), slice(4U), slice(5U).xyz, slice(6U).xyz}; };
    const auto single = [&] { return guided::Moments{repeated(slice(0U)), slice(1U), slice(2U).xyz, slice(3U).xyz}; };
    const auto narrow = [&] {
        const float4 level = slice(2U);
        return guided::Moments{metal::float4x4(slice(0U), float4(0.0F), float4(0.0F), slice(1U)), float4(level.x, 0.0F, 0.0F, level.z), float3(level.y, 0.0F, 0.0F), float3(0.0F)};
    };
    const auto flat = [&] {
        const float4 held = slice(0U);
        return guided::Moments{repeated(float4(held.x, 0.0F, 0.0F, held.y)), float4(held.z, 0.0F, 0.0F, slice(1U).x), float3(held.w, 0.0F, 0.0F), float3(0.0F)};
    };
    return guided_colored ? (guided_scalar ? single() : wide()) : guided_scalar ? flat() : narrow();
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [MOMENTS]

[[kernel]] void imaging_guided_moments(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> input [[texture(1)]],
    metal::texture2d<float, metal::access::sample> guide [[texture(2)]],
    metal::texture2d<float, metal::access::sample> weights [[texture(3)]],
    constant Imaging_guided& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Guide_measure measure = parameters.guide;
    const float2 source = float2(texture_extent(input));
    const float2 guidance = float2(texture_extent(guide));
    const float2 texels = metal::max(source, guidance);
    const float2 cell = texels / float2(texture_extent(output));
    const auto moments = [&](const int2 at) {
        const float2 uv = (float2(at) + 0.5F) / texels;
        const float weight = metal::is_null_texture(weights) ? 1.0F : metal::max(weights.sample(linear_clamp, uv * float2(texture_extent(weights))).r, 0.0F);
        return guided::Moments::of(input.sample(linear_clamp, uv * source), measure(guide.sample(linear_clamp, uv * guidance)), weight);
    };
    const guided::Moments mean =
        area_sum(shading::sample_position(position) * cell, cell, guided::Moments{}, [&](const int2 at, const float2 shares) { return shares.x * moments(at) + shares.y * moments(at + int2(1, 0)); });
    each(Steps<7U>(output.get_array_size()), [&](const uint slice) { output.write(packed(mean, slice), position, slice); });
}

// --- [BOX_FILTER]

[[kernel]] void imaging_guided_average(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::sample> input [[texture(1)]],
    constant Imaging_guided& parameters [[buffer(0)]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]],
    const uint lane [[thread_index_in_simdgroup]],
    const uint lanes [[threads_per_simdgroup]],
    const uint simdgroup [[simdgroup_index_in_threadgroup]]) {
    const auto orient = [&](const uint2 coordinates) { return guided_column ? coordinates.yx : coordinates; };
    const uint2 origin = orient(grid_position() - local);
    const uint2 extent = orient(size);
    const uint last = orient(texture_extent(input)).x - 1U;
    const uint radius = uint(parameters.radius);
    const float inverse = 1.0F / (2.0F * float(radius) + 1.0F);
    const uint width = metal::min(extent.x, lanes);
    const uint segments = radius >= width / 2U ? 1U : 1U + (width - 1U) / (2U * radius + 1U);
    const uint span = 1U + (width - 1U) / segments;
    const bool cooperative = radius > 2U && span > 1U && size.x * size.y % lanes == 0U;
    const uint index = simdgroup * lanes + lane;
    const uint2 offset = cooperative ? uint2(index % extent.x, index / extent.x) : orient(local);
    const uint2 center = origin + offset;
    const uint earlier = cooperative ? metal::min(lane, offset.x) % span : 0U;
    const uint later = cooperative ? metal::min3(lanes - lane, extent.x - offset.x, span - earlier) - 1U : 0U;
    const Worker taps{earlier, earlier + later + 1U};
    const uint2 margins(center.x + later, last - (center.x - earlier));
    const uint2 inset = metal::subsat(margins, uint2(radius));
    const uint2 overhang = metal::subsat(uint2(radius), margins);
    const uint count = last + 1U - inset.x - inset.y;
    const auto mean = [&](const uint slice) {
        const auto tap = [&](const float x) {
            const float2 at(x, float(center.y));
            return input.sample(linear_clamp, (guided_column ? at.yx : at) + 0.5F, slice);
        };
        const auto edge_sum = [&] {
            const float4 before = overhang.x > 0U ? float(overhang.x) * tap(0.0F) : float4(0.0F);
            const float repeats = float(overhang.y) + float(count % 2U);
            return before + (repeats > 0.0F ? repeats * tap(float(last - inset.y)) : float4(0.0F));
        };
        const float4 pairs = fold_share<grid_longest_side / 2U>(count / 2U, taps, float4(0.0F), [&](const uint pair, const float4 sum) { return sum + 2.0F * tap(float(inset.x + 2U * pair) + 0.5F); });
        const float4 common = earlier == 0U ? pairs + edge_sum() : pairs;
        const auto window_sum = [&] {
            const float4 before = later > 0U ? tap(float(metal::subsat(center.x, radius))) : float4(0.0F);
            const float4 after = earlier > 0U ? tap(float(last - metal::subsat(last - center.x, radius))) : float4(0.0F);
            constexpr uint bits = sizeof(uint) * CHAR_BIT;
            const Steps<bits> rounds(bits - metal::clz(span - 1U));
            const auto sums = fold(rounds, metal::float3x4(before, common, after), [&](const uint step, const metal::float3x4 held) {
                const ushort distance = ushort(1U << step);
                const float4 suffix = metal::select(float4(0.0F), metal::simd_shuffle_down(held[0], distance), later >= distance);
                const float4 middle = metal::select(float4(0.0F), metal::simd_shuffle_up(held[1], distance), earlier >= distance);
                const float4 prefix = metal::select(float4(0.0F), metal::simd_shuffle_up(held[2], distance), earlier >= distance);
                return held + metal::float3x4(suffix, middle, prefix);
            });
            return sums[0] + metal::simd_shuffle(sums[1], ushort(lane + later)) + sums[2];
        };
        return (cooperative ? window_sum() : common) * inverse;
    };
    const uint2 position = orient(center);
    const auto fitted = [&] {
        const metal::float4x4 line = unpacked(mean).line(parameters.tolerance);
        const auto kept = [&](const uint slice) { return guided_scalar ? float4(line[0].x, line[1].x, line[2].x, line[3].x) : guided_colored ? line[int(slice)] : line[slice == 0U ? 0 : 3]; };
        return each(Steps<4U>(output.get_array_size()), [&](const uint slice) { output.write(kept(slice), position, slice); });
    };
    guided_fitted ? fitted() : each(Steps<7U>(output.get_array_size()), [&](const uint slice) { output.write(mean(slice), position, slice); });
}

// --- [RECONSTRUCTION]

[[kernel]] void imaging_guided(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> guide [[texture(1)]],
    metal::texture2d_array<float, metal::access::sample> fit [[texture(2)]],
    constant Imaging_guided& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Guide_measure measure = parameters.guide;
    const float2 uv = shading::sample_position(position) / float2(texture_extent(output));
    const float3 level = measure(guide.sample(linear_clamp, uv * float2(texture_extent(guide))));
    const auto part = [&](const uint slice) { return fit.sample(linear_clamp, uv * float2(texture_extent(fit)), slice); };
    const auto line = [&] { return metal::float4x4(part(0U), guided_colored ? part(1U) : float4(0.0F), guided_colored ? part(2U) : float4(0.0F), part(guided_colored ? 3U : 1U)); };
    output.write(guided_scalar ? float4(metal::dot(part(0U), float4(level, 1.0F)), 0.0F, 0.0F, 1.0F) : guided::color_at(line(), level), position);
}
