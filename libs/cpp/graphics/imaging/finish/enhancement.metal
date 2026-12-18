#include <metal_stdlib>

#include "graphics/imaging/finish/enhancement.h"
#include "graphics/shading/color.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"

#pragma METAL fp math_mode(relaxed)

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constexpr metal::sampler pixel_sampler(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
constexpr metal::sampler mip_sampler(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear, metal::mip_filter::nearest);

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Tap>
[[gnu::always_inline]] inline auto box_mean(const uint radius, const Tap tap) -> float4 {
    const float first = 0.5F - float(radius);
    const auto paired = [&](const auto& self, const float4 sum, const uint pair) -> float4 { return pair < radius ? self(self, sum + 2.0F * tap(first + 2.0F * float(pair)), pair + 1U) : sum; };
    return paired(paired, tap(float(radius)), 0U) / float(2U * radius + 1U);
}

template <typename Sample>
inline auto subpixel_mean(const float2 at, const float2 footprint, const Sample sample) -> float4 {
    const auto tap = [&](const float2 offset) { return sample(at + offset * footprint); };
    return 0.25F * (tap(float2(-1.0F, -1.0F)) + tap(float2(1.0F, -1.0F)) + tap(float2(-1.0F, 1.0F)) + tap(float2(1.0F, 1.0F)));
}

inline auto regression(const float4 moments, const float tolerance) -> float4 {
    const float variance = metal::max(0.0F, moments.w - moments.x * moments.x);
    const float slope = (moments.z - moments.x * moments.y) / (variance + tolerance);
    return float4(slope, moments.y - slope * moments.x, 0.0F, 0.0F);
}

template <typename Level>
[[gnu::always_inline]] inline auto darkest(const int stride, const Level level) -> float {
    const auto row = [&](const int y) { return metal::min3(level(int2(-stride, y)), level(int2(0, y)), level(int2(stride, y))); };
    return stride == 0 ? level(int2(0)) : metal::min3(row(-stride), row(0), row(stride));
}

inline auto dark_sample(const float4 color, const float3 air) -> float {
    const float3 relative = unpremultiply(color).rgb / metal::max(air, FLT_MIN);
    return color.a > 0.0F ? metal::min(1.0F, metal::min3(relative.r, relative.g, relative.b)) : 1.0F;
}

inline auto pyramid_average(const metal::texture2d<float, metal::access::read> source, const uint2 target, const uint2 position) -> float4 {
    const uint2 dimensions = texture_extent(source);
    const float2 scale = float2(dimensions) / float2(target);
    const float2 low = float2(position) * scale;
    const float2 high = low + scale;
    const uint2 first = uint2(low);
    const auto tap = [&](const uint index) {
        const uint2 at = first + uint2(index % 3U, index / 3U);
        const float2 extent = metal::max(metal::min(float2(at) + 1.0F, high) - metal::max(float2(at), low), 0.0F);
        const float weight = metal::all(at < dimensions) ? extent.x * extent.y : 0.0F;
        return weight > 0.0F ? source.read(at) * weight : float4(0.0F);
    };
    const float4 square = tap(0U) + tap(1U) + tap(3U) + tap(4U);
    const auto border = [&] { return tap(2U) + tap(5U) + tap(6U) + tap(7U) + tap(8U); };
    const float4 reduced = metal::all(dimensions == 2U * target) ? square : square + border();
    return reduced / (scale.x * scale.y);
}

inline auto detail_band(const float delta, const float local, const float gain, const Detail_pyramid tone) -> float {
    constexpr float reference_steps = 7.0F;
    const float reference = metal::saturate(local) * reference_steps;
    const float edge = 1.0F - metal::smoothstep(tone.edge * 0.5F, tone.edge, metal::abs(delta));
    const auto weight = [&](const float index) { return metal::mix(tone.shadows, tone.highlights, metal::smoothstep(0.05F, 0.95F, index / reference_steps)); };
    const float weight_at = metal::mix(weight(metal::floor(reference)), weight(metal::ceil(reference)), metal::fract(reference));
    return delta * (gain - 1.0F) * edge * weight_at;
}

}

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
        const auto mean = [&](const auto image) { return subpixel_mean(at, footprint, [&](const float2 uv) { return image.sample(mip_sampler, uv); }); };
        const float4 source = mean(input);
        const float4 guided = parameters.external_guide != 0U ? mean(guide) : source;
        const float level = metal::dot(float3(parameters.luminance), unpremultiply_translucent(guided).rgb);
        const auto channels = [&](const auto... channel) {
            (output.write(float4(level, source[channel], source[channel] * level, level * level), position + uint2(0U, channel * parameters.rows)), ...);
        };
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
    const auto tap = [&](const float offset) __attribute__((always_inline)) { return input.sample(pixel_sampler, metal::clamp(float2(position) + 0.5F + step * offset, first, last)); };
    const float4 mean = box_mean(parameters.radius, tap);
    output.write(parameters.tolerance > 0.0F ? regression(mean, parameters.tolerance) : mean, position);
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
        const float2 model = fitted.sample(pixel_sampler, float2(low.x, row + float(band) * rows)).xy;
        return metal::fma(model.x, level, model.y);
    };
    const float alpha = metal::saturate(channel(3U));
    output.write(alpha > 0.0F ? float4(channel(0U), channel(1U), channel(2U), alpha) : float4(0.0F), position);
}

// --- [DEHAZE] --------------------------------------------------------------------------

[[kernel]] void dark_channel(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Dark_channel& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const auto level = [&](const int2 offset) { return dark_sample(clamped(input, int2(position) + offset), float3(parameters.air)); };
    output.write(float4(darkest(parameters.stride, level), 0.0F, 0.0F, 1.0F), position);
}

[[kernel]] void dark_minimum(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant int32_t& stride [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const auto level = [&](const int2 offset) { return clamped(input, int2(position) + offset).r; };
    output.write(float4(darkest(stride, level), 0.0F, 0.0F, 1.0F), position);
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
    const float haze = surface_depth(distance) ? metal::min(veil, dark_sample(picture.read(position), float3(parameters.air))) : 0.0F;
    output.write(float4(haze, 0.0F, 0.0F, 1.0F), position);
}

[[kernel]] void remove_haze(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> haze [[texture(2)]],
    constant Remove_haze& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float4 source = input.read(position);
    const float3 air = float3(parameters.air);
    const float3 rgb = unpremultiply(source).rgb;
    const float transmission = metal::clamp(1.0F - parameters.strength * metal::saturate(haze.read(position).r), parameters.minimum_transmission, 1.0F);
    const float3 clear = (rgb - air) / transmission + air;
    output.write(float4(metal::max(clear, metal::min(0.0F, rgb)) * source.a, source.a), position);
}

// --- [DETAIL_PYRAMID] ------------------------------------------------------------------

[[kernel]] void image_pyramid(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    output.write(pyramid_average(input, texture_extent(output), position), position);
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
        return float2(held.x + detail_band(held.y - coarse, coarse, band.gain, parameters), coarse);
    };
    const auto changed = [&](const auto& self, const float2 held, const uint remaining, const device uchar* const step) -> float {
        return remaining > 0U ? self(self, banded(held, step), remaining - 1U, next_record(step)) : held.x;
    };
    const float4 original = input.read(position);
    const float change = changed(changed, float2(0.0F, level(original)), parameters.levels, step_after<Detail_pyramid>(buffer));
    const float3 rgb = original.rgb + change * original.a;
    output.write(float4(metal::max(rgb, metal::min(0.0F, original.rgb)), original.a), position);
}
