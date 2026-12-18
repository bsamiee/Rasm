#include <metal_stdlib>

#include "graphics/effects/enhancement.h"
#include "graphics/shading/instantiation.h"

#pragma METAL fp math_mode(relaxed)

// --- [TYPES] ---------------------------------------------------------------------------

enum class Box_result : uint { mean, fitted };

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [GUIDED_FILTER]

[[kernel]] void guided_moments(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> input [[texture(1)]],
    metal::texture2d<float> guide [[texture(2)]],
    constant shader_guided_filter& record [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    const uint rows = output.get_height() / record.channels;
    const float2 extent(output.get_width(), rows);
    const float2 at = (float2(id) + 0.5F) / extent;
    const float2 footprint = 0.25F / extent;
    const float4 source = enhancement::subpixel_mean(at, footprint, [&](const float2 uv) { return input.sample(enhancement::mip_sampler, uv); });
    const float4 guided = enhancement::subpixel_mean(at, footprint, [&](const float2 uv) { return guide.sample(enhancement::mip_sampler, uv); });
    const float level = straight_luma(guided);
    const auto strip = [&](const uint channel) { output.write(enhancement::moments(source[channel], level), uint2(id.x, id.y + channel * rows)); };
    const auto strips = [&](const auto... channel) { (strip(channel), ...); };
    record.channels == 1U ? strip(0U) : strips(0U, 1U, 2U, 3U);
}

template <Box_result Result, uint Column>
[[kernel]] void guided_box(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> input [[texture(1)]],
    constant shader_guided_filter& record [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    const uint rows = output.get_height() / record.channels;
    const float first_row = float(id.y / rows * rows);
    const float2 first = float2(0.5F, first_row + 0.5F);
    const float2 last = float2(float(output.get_width()) - 0.5F, first_row + float(rows) - 0.5F);
    constexpr float2 step(1U - Column, Column);
    const auto tap = [&](const float offset) { return input.sample(enhancement::pixel_sampler, metal::clamp(float2(id) + 0.5F + step * offset, first, last)); };
    const float4 mean = enhancement::box_mean(record.reach, tap);
    output.write(Result == Box_result::fitted ? enhancement::regression(mean, record.tolerance) : mean, id);
}

INSTANTIATE_KERNEL("guided_box_rows", guided_box, Box_result::mean, 0U);
INSTANTIATE_KERNEL("guided_box_columns", guided_box, Box_result::mean, 1U);
INSTANTIATE_KERNEL("guided_fit_columns", guided_box, Box_result::fitted, 1U);

[[kernel]] void guided_filter(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> guide [[texture(1)]],
    metal::texture2d<float> fitted [[texture(2)]],
    constant shader_guided_filter& record [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    const float rows = float(fitted.get_height() / record.channels);
    const float2 low = (float2(id) + 0.5F) / float2(texture_extent(output)) * float2(fitted.get_width(), rows);
    const float row = metal::clamp(low.y, 0.5F, rows - 0.5F);
    const float level = straight_luma(guide.read(id));
    const auto channel = [&](const uint band) {
        const float2 model = fitted.sample(enhancement::pixel_sampler, float2(low.x, row + float(band) * rows)).xy;
        return enhancement::guided_value(model, level);
    };
    output.write(record.channels == 1U ? float4(channel(0U), 0.0F, 0.0F, 1.0F) : enhancement::guided_color(channel), id);
}

// --- [DEHAZE]

[[kernel]] void dark_channel(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant shader_dehaze& record [[buffer(0)]],
    constant int& stride [[buffer(1)]],
    const uint2 id [[thread_position_in_grid]]) {
    const auto level = [&](const int2 offset) { return enhancement::dark_channel(clamped(input, int2(id) + offset), record.air); };
    output.write(float4(enhancement::darkest(stride, level), 0.0F, 0.0F, 1.0F), id);
}

[[kernel]] void dark_minimum(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant int& stride [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    output.write(float4(enhancement::darkest(stride, [&](const int2 offset) { return clamped(input, int2(id) + offset).r; }), 0.0F, 0.0F, 1.0F), id);
}

[[kernel]] void depth_haze(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> depth [[texture(1)]],
    constant float& density [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    output.write(float4(enhancement::depth_haze(depth.read(id).r, density), 0.0F, 0.0F, 1.0F), id);
}

[[kernel]] void dehaze(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> haze [[texture(2)]],
    constant shader_dehaze& record [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    output.write(enhancement::dehazed(input.read(id), haze.read(id).r, record.air, record.strength, record.minimum_transmission), id);
}

// --- [DETAIL_PYRAMID]

[[kernel]] void detail_pyramid(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float> pyramid [[texture(2)]],
    constant shader_detail_tone& record [[buffer(0)]],
    const constant float* const gains [[buffer(1)]],
    const uint2 id [[thread_position_in_grid]]) {
    const float4 original = input.read(id);
    const float2 uv = (float2(id) + 0.5F) / float2(texture_extent(output));
    const auto changed = [&](const auto& self, const float sum, const float finer, const uint index) -> float {
        const auto next = [&] {
            const float coarser = straight_luma(pyramid.sample(enhancement::mip_sampler, uv, metal::level(float(index + 1U))));
            return self(self, sum + enhancement::detail_band(finer - coarser, coarser, gains[index], record), coarser, index + 1U);
        };
        return index < record.levels ? next() : sum;
    };
    output.write(enhancement::detailed(original, changed(changed, 0.0F, straight_luma(original), 0U)), id);
}
