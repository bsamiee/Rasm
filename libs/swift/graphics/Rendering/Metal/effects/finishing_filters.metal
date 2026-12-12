#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/filter.h"
#include "graphics/shading/primitives.h"

using namespace metal;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr sampler filter_pixel(coord::pixel, address::clamp_to_edge, filter::linear);
constexpr sampler filter_uv(coord::normalized, address::clamp_to_edge, filter::linear, mip_filter::nearest);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto ending_filter_extent(const metal::texture2d<float, metal::access::write> output) -> float2 { return float2(output.get_width(), output.get_height()); }

template <typename Term>
[[gnu::always_inline]] static inline auto windowed(const uint radius, const Term term) -> decltype(term(0)) {
    const auto folded = [&](const auto& self, const auto sum, const int step) -> decltype(term(0)) {
        const auto next = sum + term(step);
        return step < int(radius) ? self(self, next, step + 1) : next;
    };
    return radius == 0U ? term(0) : folded(folded, term(-int(radius)), 1 - int(radius));
}

static inline auto guide_value(const float4 color) -> float { return rec709_luma(unpremultiply(color).rgb); }

static inline auto ambient_transmission(const float channel, const float strength, const float minimum) -> float { return clamp(1.0F - strength * saturate(channel), minimum, 1.0F); }

static inline auto low_resolution_color(const texture2d<float, access::sample> image, const float2 at, const float2 footprint) -> float4 {
    const auto sample = [&](const float2 offset) { return image.sample(filter_uv, at + offset * footprint); };
    return 0.25F * (sample(float2(-1.0F, -1.0F)) + sample(float2(1.0F, -1.0F)) + sample(float2(-1.0F, 1.0F)) + sample(float2(1.0F, 1.0F)));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [GUIDED_FILTER]

[[kernel]] void finishing_guided_moments(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    texture2d<float, access::sample> input [[texture(1)]],
    texture2d<float, access::sample> guide [[texture(2)]],
    const constant uint& channels [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    const uint rows = output.get_height() / channels;
    const uint channel = id.y / rows;
    const float2 extent(output.get_width(), rows);
    const float2 at = (float2(id.x, id.y % rows) + 0.5F) / extent;
    const float2 footprint = 0.25F / extent;
    const float4 source = low_resolution_color(input, at, footprint);
    const float i = guide_value(low_resolution_color(guide, at, footprint));
    const float p = source[channel];
    output.write(float4(i, p, p * i, i * i), id);
}

[[kernel]] void finishing_guided_box(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    const constant float4& controls [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    const int rows = int(output.get_height() / uint(controls.z));
    const int first_row = int(id.y) / rows * rows;
    const int2 first(0, first_row);
    const int2 last(int(output.get_width()) - 1, first_row + rows - 1);
    const int2 step = controls.y > 0.0F ? int2(0, 1) : int2(1, 0);
    const uint radius = uint(controls.x);
    const auto sample = [&](const int i) { return input.read(uint2(clamp(int2(id) + step * i, first, last))); };
    const float4 mean = windowed(radius, sample) / float(2U * radius + 1U);
    const auto fit = [&] {
        const float variance = max(0.0F, mean.w - mean.x * mean.x);
        const float covariance = mean.z - mean.x * mean.y;
        const float slope = covariance / (variance + controls.w);
        return float4(slope, mean.y - slope * mean.x, 0.0F, 0.0F);
    };
    output.write(controls.w > 0.0F ? fit() : mean, id);
}

[[kernel]] void finishing_guided_filter(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> guide [[texture(1)]],
    texture2d<float, access::sample> fitted [[texture(2)]],
    const constant uint& channels [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    const float2 size = ending_filter_extent(output);
    const float rows = float(fitted.get_height() / channels);
    const float2 low = (float2(id) + 0.5F) / size * float2(fitted.get_width(), rows);
    const float row = clamp(low.y, 0.5F, rows - 0.5F);
    const float value = guide_value(guide.read(id));
    const auto apply = [&](const auto channel) {
        const float2 model = fitted.sample(filter_pixel, float2(low.x, row + float(channel) * rows)).xy;
        return fma(model.x, value, model.y);
    };
    const auto rgba = [&] {
        const float alpha = saturate(apply(3U));
        const float3 color(apply(0U), apply(1U), apply(2U));
        return alpha > 0.0F ? float4(color, alpha) : float4(0.0F);
    };
    output.write(channels == 1U ? float4(apply(0U), 0.0F, 0.0F, 1.0F) : rgba(), id);
}

// --- [DEHAZE]

[[kernel]] void finishing_dark_channel(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    const constant float4& air [[buffer(0)]],
    const constant float4& settings [[buffer(1)]],
    const uint2 id [[thread_position_in_grid]]) {
    constexpr sampler clamped(coord::pixel, address::clamp_to_edge);
    const int2 axis = settings.y > 0.0F ? int2(0, 1) : int2(1, 0);
    const uint radius = uint(settings.x);
    const auto filter = [&](const auto& self, const float minimum, const int step) -> float {
        const float4 color = input.read(clamped, int2(id), step * axis);
        const auto channel = [&] {
            const float3 relative = unpremultiply(color).rgb / max(air.rgb, FLT_MIN);
            return color.a > 0.0F ? min3(relative.r, relative.g, relative.b) : 1.0F;
        };
        const float reduced = min(minimum, settings.y > 0.0F ? color.r : channel());
        return step < int(radius) ? self(self, reduced, step + 1) : reduced;
    };
    output.write(float4(filter(filter, 1.0F, -int(radius)), 0.0F, 0.0F, 1.0F), id);
}

[[kernel]] void finishing_depth_haze(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> depth [[texture(1)]],
    const constant float& density [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    const float distance = depth.read(id).r;
    const float opacity = isfinite(distance) && distance > 0.0F ? optical_coverage(distance * density) : 0.0F;
    output.write(float4(opacity, 0.0F, 0.0F, 1.0F), id);
}

[[kernel]] void finishing_dehaze(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> refined [[texture(2)]],
    const constant float4& air [[buffer(0)]],
    const constant float4& settings [[buffer(1)]],
    const uint2 id [[thread_position_in_grid]]) {
    const float4 source = input.read(id);
    const float3 rgb = unpremultiply(source).rgb;
    const float transmission = ambient_transmission(refined.read(id).r, settings.x, settings.y);
    const float3 clear = (rgb - air.rgb) / transmission + air.rgb;
    output.write(float4(max(clear, min(0.0F, rgb)) * source.a, source.a), id);
}

// --- [DETAIL_PYRAMID]

[[kernel]] void finishing_detail_pyramid(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    texture2d<float, access::sample> pyramid [[texture(2)]],
    const constant float4* const settings [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    const float4 original = input.read(id);
    const float2 uv = (float2(id) + 0.5F) / ending_filter_extent(output);
    const float4 tone = settings[0];
    const uint levels = min(uint(tone.w), pyramid.get_num_mip_levels() - 1U);
    const float luminance = guide_value(original);
    const auto remap = [&](const float delta, const float local, const float gain) {
        constexpr float reference_steps = 7.0F;
        const float reference = saturate(local) * reference_steps;
        const float shadow = tone.y;
        const float highlight = tone.z;
        const auto detail = [&](const float index) {
            const float luma = index / reference_steps;
            const float weight = mix(shadow, highlight, smoothstep(0.05F, 0.95F, luma));
            const float edge = 1.0F - smoothstep(tone.x * 0.5F, tone.x, abs(delta));
            return delta * (gain - 1.0F) * edge * weight;
        };
        return mix(detail(floor(reference)), detail(ceil(reference)), fract(reference));
    };
    const auto changed = [&](const auto& self, const float sum, const float finer, const uint i) -> float {
        const float coarser = i < levels ? guide_value(pyramid.sample(filter_uv, uv, level(float(i + 1U)))) : 0.0F;
        return i < levels ? self(self, sum + remap(finer - coarser, coarser, settings[1U + i / 4U][i % 4U]), coarser, i + 1U) : sum;
    };
    const float added = changed(changed, 0.0F, luminance, 0U);
    const float3 rgb = original.rgb + added * original.a;
    output.write(float4(max(rgb, min(0.0F, original.rgb)), original.a), id);
}
