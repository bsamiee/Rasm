#include "graphics/imaging/filters/guided.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/sampling.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler half_step(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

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
    const auto seen = [&](const int2 at) {
        const float2 uv = (float2(at) + 0.5F) / texels;
        const float4 color = input.sample(half_step, uv * source);
        return guided::moments(color, guided::level_of(external ? guide.sample(half_step, uv * guidance) : color, parameters.luminance));
    };
    const metal::float3x4 mean = area_sum(
        shading::sample_position(position) * cell, cell, metal::float3x4(0.0F), [&](const int2 at, const float2 shares) { return shares.x * seen(at) + shares.y * seen(at + int2(1, 0)); });
    const uint slices = output.get_array_size();
    const auto stored = [&](const uint slice) { return slices == 1U ? float4(mean[2].x, mean[0].x, mean[1].x, mean[2].y) : mean[int(slice)]; };
    each(Steps<3U>(slices), [&](const uint slice) { output.write(stored(slice), position, slice); });
}

[[kernel]] void guided_average(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::sample> input [[texture(1)]],
    constant Guided_average& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 along = parameters.column != 0U ? float2(0.0F, 1.0F) : float2(1.0F, 0.0F);
    const Steps<grid_longest_side> pairs(parameters.radius);
    const float radius = float(pairs.count);
    const Steps<3U> slices(input.get_array_size());
    const auto mean = [&](const uint slice) {
        const auto tap = [&](const float offset) { return input.sample(half_step, shading::sample_position(position) + offset * along, slice); };
        return fold(pairs, tap(radius), [&](const uint pair, const float4 held) { return held + 2.0F * tap(2.0F * float(pair) + 0.5F - radius); }) / (2.0F * radius + 1.0F);
    };
    const auto fitted = [&] {
        const float4 first = mean(0U);
        const bool single = slices.count == 1U;
        const metal::float2x4 line = guided::line(single ? metal::float3x4(first.yyyy, first.zzzz, first.xwww) : metal::float3x4(first, mean(1U), mean(2U)), parameters.tolerance);
        return each(Steps<2U>(slices.count), [&](const uint slice) { output.write(single ? float4(line[0].x, line[1].x, 0.0F, 0.0F) : line[int(slice)], position, slice); });
    };
    parameters.tolerance > 0.0F ? fitted() : each(slices, [&](const uint slice) { output.write(mean(slice), position, slice); });
}

[[kernel]] void guided_reconstruction(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> guide [[texture(1)]],
    metal::texture2d_array<float, metal::access::sample> fit [[texture(2)]],
    constant Guide_light& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 uv = shading::sample_position(position) / float2(texture_extent(output));
    const float level = guided::level_of(guide.sample(half_step, uv * float2(texture_extent(guide))), parameters.luminance);
    const auto part = [&](const uint slice) { return fit.sample(half_step, uv * float2(texture_extent(fit)), slice); };
    const float4 slope = part(0U);
    const auto color = [&] { return guided::color_at({slope, part(1U)}, level); };
    output.write(fit.get_array_size() == 1U ? float4(metal::fma(slope.x, level, slope.y), 0.0F, 0.0F, 1.0F) : color(), position);
}
