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

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[stitchable]] auto contours(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    const Contours_parameters parameters = parameters_of<Contours_parameters>(step);
    const float4 base = dimmed(color, parameters);
    const bool lines = metal::any(float2(parameters.line_opacity) > 0.0F) && parameters.step > 0.0F;
    const bool burns = parameters.burn_opacity > 0.0F;
    const auto drawn = [&] {
        const float2 point = shading::sample_position(position);
        const float2 scale = float2(texture_extent(parameters.light)) / float2(extent);
        const float reference = metal::log2(parameters.reference_light);
        const auto stops = [&](const float2 at) {
            const float4 light = bilinear(parameters.light, at * scale, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp);
            const float level = metal::dot(unpremultiply_translucent(light).rgb, float3(parameters.luminance));
            return metal::log2(metal::max(level, FLT_MIN)) - reference;
        };
        const float value = stops(point);
        const auto lined = [&] {
            const float grad = metal::length(central_difference(stops, point, 1.0F)) * 0.5F;
            const float nearest = metal::rint(value / parameters.step) * parameters.step;
            const float width = nearest == 0.0F ? parameters.zero_width : parameters.line_width;
            const float line = grad > 0.0F ? field_stroke(value - nearest, width * grad, grad) : 0.0F;
            const bool above = nearest > 0.0F;
            return inked(base, above ? parameters.above : parameters.below, line * (above ? parameters.line_opacity.x : parameters.line_opacity.y));
        };
        const float4 marked = lines ? lined() : base;
        return burns && value > parameters.burn_stops ? inked(marked, parameters.burn, parameters.burn_opacity * hatch_coverage(parameters.hatch_geometry, point, parameters.hatch_pitch)) : marked;
    };
    return lines || burns ? drawn() : base;
}

[[stitchable]] auto isolation(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    const Isolation_parameters parameters = parameters_of<Isolation_parameters>(step);
    const float2 point = shading::sample_position(position);
    const auto covered = [&](const float2 at) { return coverage_read(parameters.mask, at / float2(extent)); };
    const float center = covered(point);
    const bool inside = center >= parameters.boundary;
    const auto outlined = [&] {
        const float reach = metal::max(0.5F * parameters.line_width, 1.0F);
        const auto rise = [&](const float2 offset) { return metal::max(metal::abs(covered(point + offset) - center), metal::abs(covered(point - offset) - center)); };
        const float slope = metal::length(float2(rise(float2(reach, 0.0F)), rise(float2(0.0F, reach)))) / reach;
        return slope > 0.0F ? field_stroke(center - parameters.boundary, parameters.line_width * slope, slope) : 0.0F;
    };
    const float4 base = inside ? color : dimmed(color, parameters);
    const float4 marked =
        inside && parameters.hatch_opacity > 0.0F ? inked(base, parameters.hatch, parameters.hatch_opacity * hatch_coverage(parameters.hatch_geometry, point, parameters.hatch_pitch)) : base;
    return parameters.line_width > 0.0F && parameters.outline_opacity > 0.0F ? inked(marked, parameters.outline, parameters.outline_opacity * outlined()) : marked;
}
