#include "graphics/imaging/color/overlays.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/varying.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename Parameters>
auto dimmed(const float4 color, const Parameters parameters) -> float4 {
    const float level = metal::dot(color.rgb, float3(parameters.luminance));
    const float3 rgb = parameters.saturation == 1.0F ? color.rgb : metal::mix(float3(level), color.rgb, parameters.saturation);
    return float4(rgb * parameters.dim, color.a);
}

auto inked(const float4 color, const metal_table_texture ink, const float opacity) -> float4 { return opacity > 0.0F ? metal::mix(color, ink.read(uint2(0U)), metal::saturate(opacity)) : color; }

auto stripe(const uint2 position, const float pitch) -> bool { return pitch > 0.0F && metal::fract((float(position.x + position.y) + 1.0F) / pitch) < 0.5F; }

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[stitchable]] auto contours(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    const Contours_parameters parameters = parameters_of<Contours_parameters>(step);
    const float2 point = float2(position) + 0.5F;
    const float2 scale = float2(texture_extent(parameters.light)) / float2(extent);
    const auto stops = [&](const float2 at) {
        const float4 light = bilinear(parameters.light, at * scale, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp);
        const float level = metal::dot(unpremultiply_translucent(light).rgb, float3(parameters.luminance));
        return metal::log2(metal::max(level, 1e-5F) / 0.18F);
    };
    const float value = stops(point);
    const float4 base = dimmed(color, parameters);
    const auto lined = [&] {
        const float grad = metal::length(central_difference(stops, point, 1.0F)) * 0.5F;
        const float nearest = metal::rint(value / parameters.step) * parameters.step;
        const float width = nearest == 0.0F ? parameters.zero_width : parameters.line_width;
        const float line = grad > 0.0F ? field_stroke(value - nearest, width * grad, grad) : 0.0F;
        return inked(base, nearest > 0.0F ? parameters.above : parameters.below, line * parameters.line_opacity);
    };
    const float4 marked = parameters.line_opacity > 0.0F && parameters.step > 0.0F ? lined() : base;
    const bool burned = value > parameters.burn_stops && stripe(position, parameters.hatch_pitch);
    return burned ? inked(marked, parameters.burn, parameters.burn_opacity) : marked;
}

[[stitchable]] auto isolation(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    const Isolation_parameters parameters = parameters_of<Isolation_parameters>(step);
    const float2 uv = (float2(position) + 0.5F) / float2(extent);
    const float center = coverage_read(parameters.mask, uv);
    const bool inside = center >= 0.5F;
    const auto crosses = [&] {
        const float2 reach = parameters.line_width / float2(extent);
        const auto boundary = [&](const float2 direction) { return (coverage_read(parameters.mask, uv + direction * reach) >= 0.5F) != inside; };
        return center == 0.5F || boundary(float2(-1, 0)) || boundary(float2(1, 0)) || boundary(float2(0, -1)) || boundary(float2(0, 1)) || boundary(float2(-1, -1)) || boundary(float2(1, -1))
               || boundary(float2(-1, 1)) || boundary(float2(1, 1));
    };
    const float4 base = inside ? color : dimmed(color, parameters);
    const bool hatched = inside && parameters.hatch_opacity > 0.0F && stripe(position, parameters.hatch_pitch);
    const float4 marked = hatched ? inked(base, parameters.hatch, parameters.hatch_opacity) : base;
    return parameters.line_width > 0.0F && parameters.outline_opacity > 0.0F && crosses() ? inked(marked, parameters.outline, parameters.outline_opacity) : marked;
}
