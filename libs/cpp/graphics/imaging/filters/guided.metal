#include <metal_stdlib>

#include "graphics/imaging/filters/guided.h"
#include "graphics/shading/color.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler half_step(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto guide_level(const float4 color, const packed_float3 weights) -> float { return metal::dot(float3(weights), unpremultiply_translucent(color).rgb); }

}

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
    const auto moments = [&](const int2 at, const float share) {
        const float2 uv = (float2(at) + 0.5F) / texels;
        const float4 color = input.sample(half_step, uv * source);
        const float level = guide_level(external ? guide.sample(half_step, uv * guidance) : color, parameters.luminance);
        return share * metal::float3x4(color, color * level, float4(level, level * level, 0.0F, 0.0F));
    };
    const metal::float3x4 mean = area_sum((float2(position) + 0.5F) * cell, cell, metal::float3x4(0.0F), [&](const int2 at, const float2 shares) {
        return moments(at, shares.x) + moments(at + int2(1, 0), shares.y);
    });
    const auto layered = [&] { each(Steps<3U>(), [&](const uint slice) { output.write(mean[int(slice)], position, slice); }); };
    output.get_array_size() == 1U ? output.write(float4(mean[2].x, mean[0].x, mean[1].x, mean[2].y), position, 0U) : layered();
}

[[kernel]] void guided_average(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::sample> input [[texture(1)]],
    constant Guided_average& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const bool column = parameters.column != 0U;
    const uint slices = input.get_array_size();
    const uint length = column ? input.get_height() : input.get_width();
    const uint index = column ? position.y : position.x;
    const uint before = metal::min(parameters.radius, index);
    const uint after = metal::min(parameters.radius, length - 1U - index);
    const uint span = before + after + 1U;
    const auto mean = [&](const uint slice) {
        const auto tap = [&](const float offset) { return input.sample(half_step, shading::sample_position(position) + (column ? float2(0.0F, offset) : float2(offset, 0.0F)), slice); };
        const auto averaged = [&] {
            const float start = -float(before);
            const float4 borders = float(parameters.radius - before) * tap(start) + float(parameters.radius - after + span % 2U) * tap(float(after));
            const float4 sum = fold(Steps<grid_longest_side / 2U>(span / 2U), borders, [&](const uint pair, const float4 held) { return held + 2.0F * tap(start + 0.5F + 2.0F * float(pair)); });
            return sum / (2.0F * float(parameters.radius) + 1.0F);
        };
        return span > 1U ? averaged() : input.read(position, slice);
    };
    const auto fitted = [&] {
        const bool single = slices == 1U;
        const float4 first = mean(0U);
        const float4 value = single ? first.yyyy : first;
        const float4 product = single ? first.zzzz : mean(1U);
        const float2 level = single ? first.xw : mean(2U).xy;
        const float variance = metal::max(0.0F, metal::fma(-level.x, level.x, level.y));
        const float4 slope = metal::fma(value, -level.x, product) / (variance + parameters.tolerance);
        const float4 offset = metal::fma(slope, -level.x, value);
        output.write(single ? float4(slope.x, offset.x, 0.0F, 0.0F) : slope, position, 0U);
        single ? void() : output.write(offset, position, 1U);
    };
    const auto smoothed = [&] { each(Steps<3U>(slices), [&](const uint slice) { output.write(mean(slice), position, slice); }); };
    parameters.tolerance > 0.0F ? fitted() : smoothed();
}

[[kernel]] void guided_reconstruction(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> guide [[texture(1)]],
    metal::texture2d_array<float, metal::access::sample> fit [[texture(2)]],
    constant Guide_light& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 uv = shading::sample_position(position) / float2(texture_extent(output));
    const float level = guide_level(guide.sample(half_step, uv * float2(texture_extent(guide))), parameters.luminance);
    const auto part = [&](const uint slice) { return fit.sample(half_step, uv * float2(texture_extent(fit)), slice); };
    const float4 slope = part(0U);
    const auto color = [&] {
        const float4 value = metal::fma(slope, level, part(1U));
        return value.a > 0.0F ? float4(value.rgb / metal::max(value.a, 1.0F), metal::min(value.a, 1.0F)) : float4(0.0F);
    };
    output.write(fit.get_array_size() == 1U ? float4(metal::fma(slope.x, level, slope.y), 0.0F, 0.0F, 1.0F) : color(), position);
}
