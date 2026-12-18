#include <metal_stdlib>

#include "graphics/imaging/finish/enhancement.h"
#include "graphics/shading/color.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"

#pragma METAL fp math_mode(relaxed)

#include "graphics/effects/enhancement.h"

// --- [GUIDED_FILTER] -------------------------------------------------------------------

[[kernel]] void guided_moments(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> input [[texture(1)]],
    metal::texture2d<float> guide [[texture(2)]],
    constant Guided_moments& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    each(position.y, parameters.rows, parameters.rows, [&](const uint row) {
        const float2 low(output.get_width(), parameters.rows);
        const float2 at = (float2(position.x, row) + 0.5F) / low;
        const float2 footprint = 0.25F / low;
        const auto mean = [&](const auto image) { return enhancement::subpixel_mean(at, footprint, [&](const float2 uv) { return image.sample(enhancement::mip_sampler, uv); }); };
        const float4 source = mean(input);
        const float4 guided = parameters.external_guide != 0U ? mean(guide) : source;
        const float level = metal::dot(float3(parameters.luminance), unpremultiply_translucent(guided).rgb);
        const auto channels = [&](const auto... channel) { (output.write(enhancement::moments(source[channel], level), position + uint2(0U, channel * parameters.rows)), ...); };
        channels(0U, 1U, 2U, 3U);
    });
}

[[kernel]] void guided_average(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> input [[texture(1)]],
    constant Guided_average& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float row = float(position.y / parameters.rows * parameters.rows);
    const float2 first(0.5F, row + 0.5F);
    const float2 last(float(output.get_width()) - 0.5F, row + float(parameters.rows) - 0.5F);
    const float2 step(1U - parameters.column, parameters.column);
    const auto tap = [&](const float offset) __attribute__((always_inline)) { return input.sample(enhancement::pixel_sampler, metal::clamp(float2(position) + 0.5F + step * offset, first, last)); };
    const float4 mean = enhancement::box_mean(parameters.radius, tap);
    output.write(parameters.tolerance > 0.0F ? enhancement::regression(mean, parameters.tolerance) : mean, position);
}

[[kernel]] void guided_reconstruction(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> guide [[texture(1)]],
    metal::texture2d<float> fitted [[texture(2)]],
    constant Guided_reconstruction& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float rows = float(parameters.rows);
    const float2 low = (float2(position) + 0.5F) / float2(texture_extent(output)) * float2(fitted.get_width(), rows);
    const float row = metal::clamp(low.y, 0.5F, rows - 0.5F);
    const float level = metal::dot(float3(parameters.luminance), unpremultiply_translucent(guide.read(position)).rgb);
    const auto channel = [&](const uint band) {
        const float2 model = fitted.sample(enhancement::pixel_sampler, float2(low.x, row + float(band) * rows)).xy;
        return enhancement::guided_value(model, level);
    };
    output.write(enhancement::guided_color(channel), position);
}

// --- [DEHAZE] --------------------------------------------------------------------------

[[kernel]] void dark_channel(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Dark_channel& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const auto level = [&](const int2 offset) { return enhancement::dark_channel(clamped(input, int2(position) + offset), float3(parameters.air)); };
    output.write(float4(enhancement::darkest(parameters.stride, level), 0.0F, 0.0F, 1.0F), position);
}

[[kernel]] void dark_minimum(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant int32_t& stride [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const auto level = [&](const int2 offset) { return clamped(input, int2(position) + offset).r; };
    output.write(float4(enhancement::darkest(stride, level), 0.0F, 0.0F, 1.0F), position);
}

[[kernel]] void depth_haze(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> depth [[texture(1)]],
    metal::texture2d<float, metal::access::read> picture [[texture(2)]],
    constant Depth_haze& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float distance = depth.read(position).r;
    const float veil = optical_coverage(distance * parameters.density);
    const float haze = surface_depth(distance) ? metal::min(veil, enhancement::dark_channel(picture.read(position), float3(parameters.air))) : 0.0F;
    output.write(float4(haze, 0.0F, 0.0F, 1.0F), position);
}

[[kernel]] void remove_haze(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> haze [[texture(2)]],
    constant Remove_haze& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    output.write(enhancement::dehazed(input.read(position), haze.read(position).r, float3(parameters.air), parameters.strength, parameters.minimum_transmission), position);
}

// --- [DETAIL_PYRAMID] ------------------------------------------------------------------

[[kernel]] void image_pyramid(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    output.write(enhancement::pyramid_reduced(input, texture_extent(output), position, enhancement::Pyramid_reduction::average), position);
}

[[kernel]] void detail_pyramid(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    const device uchar* buffer [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const Detail_pyramid parameters = *reinterpret_cast<const device Detail_pyramid*>(buffer);
    const auto level = [&](const float4 color) __attribute__((always_inline)) { return metal::dot(float3(parameters.luminance), unpremultiply_translucent(color).rgb); };
    const float2 uv = (float2(position) + 0.5F) / float2(texture_extent(output));
    const auto banded = [&](const float2 held, const device uchar* const step) {
        const Detail_level band = parameters_of<Detail_level>(step);
        constexpr metal_wrap_mode_code edge = metal_wrap_mode_code_clamp;
        const float coarse = level(bilinear(band.picture, uv * float2(texture_extent(band.picture)), edge, edge));
        return float2(held.x + enhancement::detail_band(held.y - coarse, coarse, band.gain, parameters), coarse);
    };
    const auto changed = [&](const auto& self, const float2 held, const uint remaining, const device uchar* const step) -> float {
        return remaining > 0U ? self(self, banded(held, step), remaining - 1U, next_record(step)) : held.x;
    };
    const float4 original = input.read(position);
    const float change = changed(changed, float2(0.0F, level(original)), parameters.levels, step_after<Detail_pyramid>(buffer));
    output.write(enhancement::detailed(original, change), position);
}
