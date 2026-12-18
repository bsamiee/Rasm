#include <SwiftUI/SwiftUI_Metal.h>

#include "graphics/effects/viewport_operations.h"
#include "graphics/shading/color.h"
#include "graphics/shading/lines.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[stitchable]] half4 viewport_isolines(
    const float2 position, SwiftUI::Layer layer, const float4 bounds, const float pixel, const float4 levels, const float2 widths, const half4 low, const half4 high, const half4 ink) {
    const float2 inset = 0.5F * metal::min(float2(pixel), bounds.zw);
    const auto scalar = [&](const float2 at) { return float(straight_luma(layer.sample(metal::clamp(at, bounds.xy + inset, bounds.xy + bounds.zw - inset)))); };
    const half4 source = layer.sample(position);
    const float luminance = float(straight_luma(source));
    const float level = (luminance - levels.y) / levels.x;
    const float2 delta = metal::abs(central_difference(scalar, position, pixel));
    const float footprint = (delta.x + delta.y) * 0.5F / levels.x;
    const float coverage = shading::isoline(float2(level, footprint), widths, levels.z);
    const float band = metal::saturate(metal::mix(luminance, levels.y + (metal::floor(level) + 0.5F) * levels.x, levels.w));
    const half4 fill = metal::mix(low, high, half(band));
    const half4 line = ink * half(coverage);
    return (line + fill * (1.0H - line.a)) * source.a;
}
