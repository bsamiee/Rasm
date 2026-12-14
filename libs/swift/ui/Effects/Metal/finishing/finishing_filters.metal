#include <metal_stdlib>

#include "graphics/effects/finishing.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/sampling.h"

// --- [TYPES] ---------------------------------------------------------------------------

enum class Box_result : uint {
    mean,
    fitted,
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr metal::sampler filter_pixel(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
constexpr metal::sampler filter_uv(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear, metal::mip_filter::nearest);

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Tap>
[[gnu::always_inline]] static inline auto box_mean(const uint radius, const Tap tap) -> float4 {
    const float first = 0.5F - float(radius);
    const auto paired = [&](const auto& self, const float4 sum, const uint pair) -> float4 { return pair < radius ? self(self, sum + 2.0F * tap(first + 2.0F * float(pair)), pair + 1U) : sum; };
    return paired(paired, tap(float(radius)), 0U) / float(2U * radius + 1U);
}

static inline auto low_resolution_color(const metal::texture2d<float> image, const float2 at, const float2 footprint) -> float4 {
    const auto sample = [&](const float2 offset) { return image.sample(filter_uv, at + offset * footprint); };
    return 0.25F * (sample(float2(-1.0F, -1.0F)) + sample(float2(1.0F, -1.0F)) + sample(float2(-1.0F, 1.0F)) + sample(float2(1.0F, 1.0F)));
}

template <typename Level>
[[gnu::always_inline]] static inline auto darkest(const int stride, const Level level) -> float {
    const auto row = [&](const int y) { return metal::min3(level(int2(-stride, y)), level(int2(0, y)), level(int2(stride, y))); };
    return metal::min3(row(-stride), row(0), row(stride));
}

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
    const float4 source = low_resolution_color(input, at, footprint);
    const float level = straight_luma(low_resolution_color(guide, at, footprint));
    const auto strip = [&](const uint channel) { output.write(float4(level, source[channel], source[channel] * level, level * level), uint2(id.x, id.y + channel * rows)); };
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
    const float4 mean = box_mean(record.reach, [&](const float offset) { return input.sample(filter_pixel, metal::clamp(float2(id) + 0.5F + step * offset, first, last)); });
    const auto fitted = [&] {
        const float variance = metal::max(0.0F, mean.w - mean.x * mean.x);
        const float slope = (mean.z - mean.x * mean.y) / (variance + record.tolerance);
        return float4(slope, mean.y - slope * mean.x, 0.0F, 0.0F);
    };
    output.write(Result == Box_result::fitted ? fitted() : mean, id);
}

template [[host_name("guided_box_rows")]] [[kernel]] decltype(guided_box<Box_result::mean, 0U>) guided_box<Box_result::mean, 0U>;
template [[host_name("guided_box_columns")]] [[kernel]] decltype(guided_box<Box_result::mean, 1U>) guided_box<Box_result::mean, 1U>;
template [[host_name("guided_fit_columns")]] [[kernel]] decltype(guided_box<Box_result::fitted, 1U>) guided_box<Box_result::fitted, 1U>;

[[kernel]] void guided_filter(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> guide [[texture(1)]],
    metal::texture2d<float> fitted [[texture(2)]],
    constant shader_guided_filter& record [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    const float rows = float(fitted.get_height() / record.channels);
    const float2 low = (float2(id) + 0.5F) / float2(texture_extent(output)) * float2(fitted.get_width(), rows);
    const float row = metal::clamp(low.y, 0.5F, rows - 0.5F);
    const float level = straight_luma(guide.read(id));
    const auto apply = [&](const uint channel) {
        const float2 model = fitted.sample(filter_pixel, float2(low.x, row + float(channel) * rows)).xy;
        return metal::fma(model.x, level, model.y);
    };
    const auto rgba = [&] {
        const float alpha = metal::saturate(apply(3U));
        const float3 color(apply(0U), apply(1U), apply(2U));
        return alpha > 0.0F ? float4(color, alpha) : float4(0.0F);
    };
    output.write(record.channels == 1U ? float4(apply(0U), 0.0F, 0.0F, 1.0F) : rgba(), id);
}

// --- [DEHAZE]

[[kernel]] void dark_channel(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant shader_dehaze& record [[buffer(0)]],
    constant int& stride [[buffer(1)]],
    const uint2 id [[thread_position_in_grid]]) {
    const auto level = [&](const int2 offset) {
        const float4 color = clamped(input, int2(id) + offset);
        const float3 relative = unpremultiply(color).rgb / metal::max(record.air, FLT_MIN);
        return color.a > 0.0F ? metal::min(1.0F, metal::min3(relative.r, relative.g, relative.b)) : 1.0F;
    };
    output.write(float4(darkest(stride, level), 0.0F, 0.0F, 1.0F), id);
}

[[kernel]] void dark_minimum(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant int& stride [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    output.write(float4(darkest(stride, [&](const int2 offset) { return clamped(input, int2(id) + offset).r; }), 0.0F, 0.0F, 1.0F), id);
}

[[kernel]] void depth_haze(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> depth [[texture(1)]],
    constant float& density [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    const float distance = depth.read(id).r;
    const float opacity = metal::isfinite(distance) && distance > 0.0F ? optical_coverage(distance * density) : 0.0F;
    output.write(float4(opacity, 0.0F, 0.0F, 1.0F), id);
}

[[kernel]] void dehaze(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> haze [[texture(2)]],
    constant shader_dehaze& record [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    const float4 source = input.read(id);
    const float3 rgb = unpremultiply(source).rgb;
    const float transmission = metal::clamp(1.0F - record.strength * metal::saturate(haze.read(id).r), record.minimum_transmission, 1.0F);
    const float3 clear = (rgb - record.air) / transmission + record.air;
    output.write(float4(metal::max(clear, metal::min(0.0F, rgb)) * source.a, source.a), id);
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
    const auto remapped = [&](const float delta, const float local, const float gain) {
        constexpr float reference_steps = 7.0F;
        const float reference = metal::saturate(local) * reference_steps;
        const float edge = 1.0F - metal::smoothstep(record.edge * 0.5F, record.edge, metal::abs(delta));
        const auto weight = [&](const float index) { return metal::mix(record.shadows, record.highlights, metal::smoothstep(0.05F, 0.95F, index / reference_steps)); };
        return delta * (gain - 1.0F) * edge * metal::mix(weight(metal::floor(reference)), weight(metal::ceil(reference)), metal::fract(reference));
    };
    const auto changed = [&](const auto& self, const float sum, const float finer, const uint index) -> float {
        const auto next = [&] {
            const float coarser = straight_luma(pyramid.sample(filter_uv, uv, metal::level(float(index + 1U))));
            return self(self, sum + remapped(finer - coarser, coarser, gains[index]), coarser, index + 1U);
        };
        return index < record.levels ? next() : sum;
    };
    const float3 rgb = original.rgb + changed(changed, 0.0F, straight_luma(original), 0U) * original.a;
    output.write(float4(metal::max(rgb, metal::min(0.0F, original.rgb)), original.a), id);
}
