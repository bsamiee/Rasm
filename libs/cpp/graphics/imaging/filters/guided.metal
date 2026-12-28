#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "guided.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler linear_clamp(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [MOMENTS]

[[kernel]] void guided_moments(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> input [[texture(1)]],
    metal::texture2d<float, metal::access::sample> guide [[texture(2)]],
    constant Guide_light& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const bool external = parameters.external != 0U;
    const float2 source = float2(texture_extent(input));
    const float2 guidance = external ? float2(texture_extent(guide)) : source;
    const float2 texels = metal::max(source, guidance);
    const float2 cell = texels / float2(texture_extent(output));
    const auto sample_moments = [&](const int2 at) {
        const float2 uv = (float2(at) + 0.5F) / texels;
        const float4 color = input.sample(linear_clamp, uv * source);
        return guided::moments(color, guided::level_of(external ? guide.sample(linear_clamp, uv * guidance) : color, parameters.luminance));
    };
    const metal::float3x4 mean = area_sum(shading::sample_position(position) * cell, cell, metal::float3x4(0.0F), [&](const int2 at, const float2 shares) {
        return shares.x * sample_moments(at) + shares.y * sample_moments(at + int2(1, 0));
    });
    const uint slices = output.get_array_size();
    const auto pack_moments = [&](const uint slice) { return slices == 1U ? float4(mean[2].x, mean[0].x, mean[1].x, mean[2].y) : mean[int(slice)]; };
    each(Steps<3U>(slices), [&](const uint slice) { output.write(pack_moments(slice), position, slice); });
}

// --- [BOX_FILTER]

[[kernel]] void guided_average(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::sample> input [[texture(1)]],
    constant Guided_average& parameters [[buffer(0)]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]],
    const uint lane [[thread_index_in_simdgroup]],
    const uint lanes [[threads_per_simdgroup]],
    const uint simdgroup [[simdgroup_index_in_threadgroup]]) {
    const bool column = parameters.column != 0U;
    const auto orient = [&](const uint2 coordinates) { return column ? coordinates.yx : coordinates; };
    const uint2 origin = orient(grid_position() - local);
    const uint2 extent = orient(size);
    const uint last = orient(texture_extent(input)).x - 1U;
    const uint radius = parameters.radius;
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
            return input.sample(linear_clamp, (column ? at.yx : at) + 0.5F, slice);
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
    const Steps<3U> slices(input.get_array_size());
    const auto write_coefficients = [&] {
        const float4 first_mean = mean(0U);
        const bool single = slices.count == 1U;
        const metal::float2x4 line = guided::line(single ? metal::float3x4(first_mean.yyyy, first_mean.zzzz, first_mean.xwww) : metal::float3x4(first_mean, mean(1U), mean(2U)), parameters.tolerance);
        return each(Steps<2U>(slices.count), [&](const uint slice) { output.write(single ? float4(line[0].x, line[1].x, 0.0F, 0.0F) : line[int(slice)], position, slice); });
    };
    parameters.tolerance > 0.0F ? write_coefficients() : each(slices, [&](const uint slice) { output.write(mean(slice), position, slice); });
}

// --- [RECONSTRUCTION]

[[kernel]] void guided_reconstruction(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> guide [[texture(1)]],
    metal::texture2d_array<float, metal::access::sample> fit [[texture(2)]],
    constant Guide_light& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 uv = shading::sample_position(position) / float2(texture_extent(output));
    const float level = guided::level_of(guide.sample(linear_clamp, uv * float2(texture_extent(guide))), parameters.luminance);
    const auto part = [&](const uint slice) { return fit.sample(linear_clamp, uv * float2(texture_extent(fit)), slice); };
    const float4 slope = part(0U);
    const auto reconstruct = [&] { return guided::color_at({slope, part(1U)}, level); };
    output.write(fit.get_array_size() == 1U ? float4(metal::fma(slope.x, level, slope.y), 0.0F, 0.0F, 1.0F) : reconstruct(), position);
}
