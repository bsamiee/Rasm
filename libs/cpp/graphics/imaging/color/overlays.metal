#include "graphics/imaging/color/overlays.h"
#include "graphics/shading/blend.h"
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

auto inked(const float4 color, const metal_table_texture ink, const float opacity) -> float4 {
    return opacity > 0.0F ? blend_normal_premul(color, metal::saturate(opacity) * ink.read(uint2(0U))) : color;
}

auto stripe(const float2 point, const float pitch, const Hatch_geometry geometry) -> float {
    const auto covered = [&] {
        const float2 normal = rotation(geometry.turn) * float2(1.0F);
        const float phase = metal::fract(metal::dot(point, normal) / pitch + geometry.phase);
        const float width = geometry.filter_width * (metal::abs(normal.x) + metal::abs(normal.y)) / pitch;
        const auto filtered = [&] {
            const float span = metal::fract(width);
            const float start = metal::fract(phase - metal::fract(width * 0.5F));
            const float before_wrap = metal::min(span, 1.0F - start);
            const float tail = metal::clamp(geometry.duty - start, 0.0F, before_wrap) + metal::min(span - before_wrap, geometry.duty);
            return metal::saturate(geometry.duty + (tail - span * geometry.duty) / width);
        };
        return width <= 1e-4F ? float(phase < geometry.duty) : metal::isfinite(width) ? filtered() : geometry.duty;
    };
    return pitch > 0.0F ? covered() : 0.0F;
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[stitchable]] auto contours(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    const Contours_parameters parameters = parameters_of<Contours_parameters>(step);
    const float2 point = float2(position) + 0.5F;
    const float2 scale = float2(texture_extent(parameters.light)) / float2(extent);
    const auto stops = [&](const float2 at) {
        const float4 light = bilinear(parameters.light, at * scale, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp);
        const float level = metal::dot(unpremultiply_translucent(light).rgb, float3(parameters.luminance));
        return metal::log2(metal::max(level, FLT_MIN)) - metal::log2(parameters.reference_light);
    };
    const float value = stops(point);
    const float4 base = dimmed(color, parameters);
    const auto lined = [&] {
        const float grad = metal::length(central_difference(stops, point, 1.0F)) * 0.5F;
        const float nearest = metal::rint(value / parameters.step) * parameters.step;
        const float width = nearest == 0.0F ? parameters.zero_width : parameters.line_width;
        const float line = grad > 0.0F ? field_stroke(value - nearest, width * grad, grad) : 0.0F;
        const bool above = nearest > 0.0F;
        return inked(base, above ? parameters.above : parameters.below, line * (above ? parameters.line_opacity.x : parameters.line_opacity.y));
    };
    const float4 marked = metal::any(float2(parameters.line_opacity) > 0.0F) && parameters.step > 0.0F ? lined() : base;
    return value > parameters.burn_stops && parameters.burn_opacity > 0.0F ? inked(marked, parameters.burn, parameters.burn_opacity * stripe(point, parameters.hatch_pitch, parameters.hatch_geometry))
                                                                           : marked;
}

[[stitchable]] auto isolation(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    const Isolation_parameters parameters = parameters_of<Isolation_parameters>(step);
    const float2 point = float2(position) + 0.5F;
    const float2 uv = point / float2(extent);
    const float center = coverage_read(parameters.mask, uv);
    const bool inside = center >= parameters.boundary;
    const auto crosses = [&] {
        const float2 reach = parameters.line_width / float2(extent);
        const auto boundary = [&](const auto... direction) { return (... || ((coverage_read(parameters.mask, uv + direction * reach) >= parameters.boundary) != inside)); };
        return (center == parameters.boundary && center > 0.0F && center < 1.0F)
               || boundary(float2(-1.0F, 0.0F), float2(1.0F, 0.0F), float2(0.0F, -1.0F), float2(0.0F, 1.0F), float2(-1.0F), float2(1.0F, -1.0F), float2(-1.0F, 1.0F), float2(1.0F));
    };
    const float4 base = inside ? color : dimmed(color, parameters);
    const float4 marked = inside && parameters.hatch_opacity > 0.0F ? inked(base, parameters.hatch, parameters.hatch_opacity * stripe(point, parameters.hatch_pitch, parameters.hatch_geometry)) : base;
    return parameters.line_width > 0.0F && parameters.outline_opacity > 0.0F && crosses() ? inked(marked, parameters.outline, parameters.outline_opacity) : marked;
}
