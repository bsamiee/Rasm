#include <metal_stdlib>

#include "graphics/effects/finishing.h"
#include "graphics/imaging/finish/enhancement.h"
#include "graphics/shading/instantiation.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [GUIDED_FILTER]

[[kernel]] void guided_moments(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> input [[texture(1)]],
    metal::texture2d<float> guide [[texture(2)]],
    constant shader_guided_filter& record [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    const uint rows = output.get_height() / record.channels;
    enhancement::guided_moments(output, input, guide, id, rows, record.channels, !metal::is_null_texture(guide), [](const float4 color) { return straight_luma(color); });
}

template <uint Column, bool Fitted = false>
[[kernel]] void guided_box(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> input [[texture(1)]],
    constant shader_guided_filter& record [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    const uint rows = output.get_height() / record.channels;
    constexpr float2 step(1U - Column, Column);
    output.write(enhancement::guided_average(input, id, rows, record.reach, step, Fitted ? record.tolerance : 0.0F), id);
}

INSTANTIATE_KERNEL("guided_box_rows", guided_box, 0U);
INSTANTIATE_KERNEL("guided_box_columns", guided_box, 1U);
INSTANTIATE_KERNEL("guided_fit_columns", guided_box, 1U, true);

[[kernel]] void guided_filter(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> guide [[texture(1)]],
    metal::texture2d<float> fitted [[texture(2)]],
    constant shader_guided_filter& record [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    const uint rows = fitted.get_height() / record.channels;
    output.write(enhancement::guided_reconstruction(fitted, guide, id, texture_extent(output), rows, record.channels, [](const float4 color) { return straight_luma(color); }), id);
}

// --- [DEHAZING]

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

// --- [PYRAMIDS]

[[kernel]] void detail_pyramid(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float> pyramid [[texture(2)]],
    constant shader_detail_tone& record [[buffer(0)]],
    const constant float* const gains [[buffer(1)]],
    const uint2 id [[thread_position_in_grid]]) {
    constexpr metal::sampler mip_level(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear, metal::mip_filter::nearest);
    const float4 original = input.read(id);
    const float2 uv = (float2(id) + 0.5F) / float2(texture_extent(output));
    const float change = fold(0U, record.levels, 1U, float2(0.0F, straight_luma(original)), [&](const uint index, const float2 held) {
        const float coarser = straight_luma(pyramid.sample(mip_level, uv, metal::level(float(index + 1U))));
        return float2(held.x + enhancement::detail_band(held.y - coarser, coarser, gains[index], record), coarser);
    }).x;
    output.write(enhancement::detailed(original, change), id);
}
