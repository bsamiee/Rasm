#include "graphics/shading/finishing.h"
#include "surface.h"

using namespace finishing;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[stitchable]] half4 finishing_gain_map(const float2 position,
    const half4 color,
    const float4 bounds,
    const float3 minimum,
    const float3 maximum,
    const float3 gamma,
    const float3 standard_offset,
    const float3 alternate_offset,
    const float2 display,
    const texture2d<half> gain) {
    constexpr sampler linear(coord::normalized, address::clamp_to_edge, filter::linear);
    const float3 sample = float3(gain.sample(linear, swiftui_normalized_uv(position, bounds)).rgb);
    const float3 value = display.y > 0.0F ? float3(sample.r) : sample;
    return display.x > 0.0F ? half4(gain_applied(float4(color), value, {minimum, maximum, gamma, standard_offset, alternate_offset}, display.x)) : color;
}

[[stitchable]] half4 finishing_light_leak(const float2 position, const half4 color, const float4 bounds, const float4 animation, const float2 seed, const half4 tint) {
    const uint style = uint(seed.x) | (uint(seed.y) << 16U);
    return half4(leaked(float4(color), swiftui_normalized_uv(position, bounds), bounds.z / metal::max(bounds.w, FLT_MIN), animation, float4(tint), style));
}

[[stitchable]] half4 finishing_deband(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const float4 settings) {
    const auto tap = [&](const float2 at) { return float4(swiftui_sample_clamped(layer, at, bounds)); };
    return half4(debanded(tap, position, {settings.x, settings.y, settings.z, settings.w}));
}

[[stitchable]] half4 finishing_edge_antialias(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const float4 settings) {
    const auto tap = [&](const float2 at) { return float4(swiftui_sample_clamped(layer, at, bounds)); };
    return half4(edge_antialiased(tap, [](const float2) { return 0.0F; }, position, settings.z, {settings.x, uint(settings.y), settings.w > 0.0F}));
}

[[stitchable]] half4 finishing_edge_antialias_mask(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const float4 settings, const texture2d<half> mask) {
    constexpr sampler linear(coord::normalized, address::clamp_to_edge, filter::linear);
    const auto tap = [&](const float2 at) { return float4(swiftui_sample_clamped(layer, at, bounds)); };
    const auto excluded = [&](const float2 at) { return float(mask.sample(linear, swiftui_normalized_uv(at, bounds)).r); };
    return half4(edge_antialiased(tap, excluded, position, settings.z, {settings.x, uint(settings.y), settings.w > 0.0F}));
}

[[stitchable]] half4 finishing_line_engraving(const float2 position, const half4 color, const float4 bounds, const float4 settings, const half4 ink, const half4 paper) {
    const Engraving style = engraving(settings, float4(ink), float4(paper));
    return half4(engraved(float4(color), position - bounds.xy, float2(0.0F), swiftui_pixel_width(position), style));
}

[[stitchable]] half4 finishing_line_engraving_relief(
    const float2 position, const half4 color, const float4 bounds, const float4 settings, const half4 ink, const half4 paper, const float is_normal, const texture2d<half> relief) {
    constexpr sampler linear(coord::normalized, address::clamp_to_edge, filter::linear);
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const auto height = [&](const float2 p) { return float(relief.sample(linear, p).r); };
    const float footprint = swiftui_pixel_width(position);
    const float2 dx(footprint / max(bounds.z, 1.0F), 0.0F);
    const float2 dy(0.0F, footprint / max(bounds.w, 1.0F));
    const float2 shape = is_normal > 0.0F ? float2(relief.sample(linear, uv).rg) * 2.0F - 1.0F : float2(height(uv + dx) - height(uv - dx), height(uv + dy) - height(uv - dy)) * 0.5F;
    const Engraving style = engraving(settings, float4(ink), float4(paper));
    return half4(engraved(float4(color), position - bounds.xy, shape, footprint, style));
}
