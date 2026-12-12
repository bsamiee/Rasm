#include <SwiftUI/SwiftUI_Metal.h>

#include "viewport/marks.h"
#include "graphics/shading/color.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[stitchable]] half4 viewport_isolines(const float2 position, SwiftUI::Layer layer, const float4 levels, const float band_mix, const half4 low, const half4 high, const half4 ink) {
    const auto scalar = [&](const float2 offset) { return float(rec709_luma(unpremultiply(layer.sample(position + offset)).rgb)); };
    const half4 source = layer.sample(position);
    const float luminance = float(rec709_luma(unpremultiply(source).rgb));
    const float level = (luminance - levels.y) / levels.x;
    const float dx = metal::abs(scalar(float2(1.0F, 0.0F)) - scalar(float2(-1.0F, 0.0F)));
    const float dy = metal::abs(scalar(float2(0.0F, 1.0F)) - scalar(float2(0.0F, -1.0F)));
    const float footprint = (dx + dy) * 0.5F / levels.x;
    const float coverage = viewport::isoline(level, footprint, levels.w, levels.z);
    const float band = metal::saturate(metal::mix(luminance, levels.y + (metal::floor(level) + 0.5F) * levels.x, band_mix));
    const half4 fill = metal::mix(low, high, half(band));
    const half4 line = ink * half(coverage);
    return (line + fill * (1.0H - line.a)) * source.a;
}
