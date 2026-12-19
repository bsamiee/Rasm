#include <metal_stdlib>

#include "graphics/effects/enhancement.h"
#include "graphics/imaging/finish/enhancement.h"
#include "graphics/imaging/grid.h"
#include "graphics/shading/color.h"
#include "graphics/shading/sampling.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto luminance(const float4 color, const float3 coefficients) -> float { return metal::dot(coefficients, color.rgb) / translucency(color.a); }

}

// --- [GUIDED_FILTER] -------------------------------------------------------------------

[[kernel]] void guided_moments(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> input [[texture(1)]],
    metal::texture2d<float> guide [[texture(2)]],
    constant Guided_moments& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    each(position.y, parameters.rows, parameters.rows, [&](const uint) {
        const auto level = [&](const float4 color) { return luminance(color, float3(parameters.luminance)); };
        enhancement::guided_moments(output, input, guide, position, parameters.rows, 4U, parameters.external_guide != 0U, level);
    });
}

[[kernel]] void guided_average(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> input [[texture(1)]],
    constant Guided_average& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    const float2 step(1U - parameters.column, parameters.column);
    output.write(enhancement::guided_average(input, position, parameters.rows, parameters.radius, step, parameters.tolerance), position);
}

[[kernel]] void guided_reconstruction(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> guide [[texture(1)]],
    metal::texture2d<float> fitted [[texture(2)]],
    constant Guided_reconstruction& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    const float level = luminance(guide.read(position), float3(parameters.luminance));
    output.write(enhancement::guided_reconstruction(fitted, position, texture_extent(output), parameters.rows, 4U, level), position);
}

// --- [DEHAZE] --------------------------------------------------------------------------

[[kernel]] void dark_channel(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Dark_channel& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    const auto level = [&](const int2 offset) { return enhancement::dark_channel(clamped(input, int2(position) + offset), float3(parameters.air)); };
    output.write(float4(enhancement::darkest(parameters.stride, level), 0.0F, 0.0F, 1.0F), position);
}

[[kernel]] void dark_minimum(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant int32_t& stride [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    const auto level = [&](const int2 offset) { return clamped(input, int2(position) + offset).r; };
    output.write(float4(enhancement::darkest(stride, level), 0.0F, 0.0F, 1.0F), position);
}

[[kernel]] void depth_haze(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> depth [[texture(1)]],
    metal::texture2d<float, metal::access::read> picture [[texture(2)]],
    constant Depth_haze& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    const float distance = depth.read(position).r;
    const float veil = enhancement::depth_haze(distance, parameters.density);
    const float haze = veil > 0.0F ? metal::min(veil, enhancement::dark_channel(picture.read(position), float3(parameters.air))) : 0.0F;
    output.write(float4(haze, 0.0F, 0.0F, 1.0F), position);
}

[[kernel]] void remove_haze(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> haze [[texture(2)]],
    constant Remove_haze& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    output.write(enhancement::dehazed(input.read(position), haze.read(position).r, float3(parameters.air), parameters.strength, parameters.minimum_transmission), position);
}

// --- [DETAIL_PYRAMID] ------------------------------------------------------------------

[[kernel]] void image_pyramid(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> input [[texture(1)]], constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    output.write(enhancement::pyramid_reduced(input, texture_extent(output), position, enhancement::Pyramid_reduction::average), position);
}

[[kernel]] void detail_pyramid(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    const device uchar* buffer [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    const Detail_pyramid parameters = *reinterpret_cast<const device Detail_pyramid*>(buffer);
    const float4 original = input.read(position);
    const auto applied = [&] {
        const float2 uv = (float2(position) + 0.5F) / float2(texture_extent(output));
        const struct {
            float2 band;
            const device uchar* record;
        } start{float2(0.0F, luminance(original, float3(parameters.luminance))), step_after<Detail_pyramid>(buffer)};
        const float change = fold(0U, parameters.levels, 1U, start, [&](const uint, const auto held) {
            const Detail_level band = parameters_of<Detail_level>(held.record);
            constexpr metal_wrap_mode_code edge = metal_wrap_mode_code_clamp;
            const float coarse = luminance(bilinear(band.picture, uv * float2(texture_extent(band.picture)), edge, edge), float3(parameters.luminance));
            return decltype(start){float2(held.band.x + enhancement::detail_band(held.band.y - coarse, coarse, band.gain, parameters), coarse), next_record(held.record)};
        }).band.x;
        return enhancement::detailed(original, change);
    };
    output.write(original.a == 0.0F || parameters.levels == 0U ? original : applied(), position);
}
