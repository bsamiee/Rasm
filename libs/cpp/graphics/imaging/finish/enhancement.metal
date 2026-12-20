#include <metal_stdlib>

#include "graphics/effects/enhancement.h"
#include "graphics/imaging/finish/enhancement.h"
#include "graphics/imaging/grid.h"
#include "graphics/shading/sampling.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename Sample>
static inline auto dark_measure(const int32_t stride, const uint2 position, const Sample sample) -> float4 {
    const float level = enhancement::darkest(stride, [&](const int2 offset) { return sample(int2(position) + offset); });
    return float4(level, 0.0F, 0.0F, 1.0F);
}

}

// --- [GUIDED_FILTER] -------------------------------------------------------------------

[[kernel]] void guided_moments(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> input [[texture(1)]],
    metal::texture2d<float> guide [[texture(2)]],
    constant Guided_moments& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    each(0U, uint(position.y < parameters.rows), 1U, [&](const uint) {
        const auto level = [&](const float4 color) { return enhancement::guide_level(color, parameters.luminance); };
        enhancement::guided_moments(output, input, guide, position, parameters.rows, 4U, parameters.external_guide != 0U, level);
    });
}

[[kernel]] void guided_average(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> input [[texture(1)]],
    constant Guided_average& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    const float2 step = parameters.column == 0U ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F);
    output.write(enhancement::guided_average(input, position, parameters.rows, parameters.radius, step, parameters.tolerance), position);
}

[[kernel]] void guided_reconstruction(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> guide [[texture(1)]],
    metal::texture2d<float> fitted [[texture(2)]],
    constant Guided_reconstruction& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    const auto level = [&](const float4 color) { return enhancement::guide_level(color, parameters.luminance); };
    output.write(enhancement::guided_reconstruction(fitted, guide, position, texture_extent(output), parameters.rows, 4U, level), position);
}

// --- [DEHAZE] --------------------------------------------------------------------------

[[kernel]] void dark_channel(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Dark_channel& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    const auto level = [&](const int2 at) { return enhancement::dark_channel(clamped(input, at), float3(parameters.air)); };
    output.write(dark_measure(parameters.stride, position, level), position);
}

[[kernel]] void dark_minimum(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant int32_t& stride [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    output.write(dark_measure(stride, position, [&](const int2 at) { return clamped(input, at).r; }), position);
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
    const float4 color = input.read(position);
    const auto cleared = [&] { return enhancement::dehazed(color, haze.read(position).r, float3(parameters.air), parameters.strength, parameters.minimum_transmission); };
    const bool affected = color.a > 0.0F && parameters.strength > 0.0F && parameters.minimum_transmission < 1.0F;
    output.write(affected ? cleared() : color, position);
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
        } start{float2(0.0F, enhancement::guide_level(original, parameters.luminance)), step_after<Detail_pyramid>(buffer)};
        const float change = fold(0U, parameters.levels, 1U, start, [&](const uint, const auto held) {
            const Detail_level band = parameters_of<Detail_level>(held.record);
            constexpr metal_wrap_mode_code edge = metal_wrap_mode_code_clamp;
            const float coarse = enhancement::guide_level(bilinear(band.picture, uv * float2(texture_extent(band.picture)), edge, edge), parameters.luminance);
            return decltype(start){float2(held.band.x + enhancement::detail_band(held.band.y - coarse, coarse, band.gain, parameters), coarse), next_record(held.record)};
        }).band.x;
        return change != 0.0F ? enhancement::detailed(original, change) : original;
    };
    const bool active = original.a > 0.0F && parameters.levels > 0U && (parameters.shadows != 0.0F || parameters.highlights != 0.0F);
    output.write(active ? applied() : original, position);
}
