#include <SwiftUI/SwiftUI_Metal.h>

#include "graphics/charts/scaled.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/value_scale.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[stitchable]] half4 viewport_isolines(const float2 position,
    SwiftUI::Layer layer,
    const float4 bounds,
    const float pixel,
    const float interval,
    const float origin,
    const float index_every,
    const float fill_share,
    const float2 widths,
    const half4 low,
    const half4 high,
    const half4 ink) {
    const float2 inset = 0.5F * metal::min(float2(pixel), bounds.zw);
    const float2 first = bounds.xy + inset;
    const float2 last = bounds.xy + bounds.zw - inset;
    const half4 source = layer.sample(position);
    const float light = float(luminance(source));
    const auto slope = [&](const float2 axis) {
        const float2 lower = metal::clamp(position - pixel * axis, first, last);
        const float2 upper = metal::clamp(position + pixel * axis, first, last);
        const float span = metal::dot(upper - lower, axis);
        const auto luma = [&](const float2 p) { return float(luminance(layer.sample(p))); };
        return span > 0.0F ? metal::abs(luma(upper) - luma(lower)) * (pixel / span) : 0.0F;
    };
    const value_scale scale{0.0F, 1.0F, 0.0F, 0.0F, 1.0F, origin, interval, fill_share, value_transfer_linear};
    const chart_isolines lines{origin, interval, index_every, packed_float2(widths), packed_float4(float4(ink))};
    const float coverage = charts::isoline_ink(lines, scale, light, float2(slope(float2(1.0F, 0.0F)), slope(float2(0.0F, 1.0F))));
    const float share = metal::saturate(light);
    const half4 fill = metal::mix(low, high, half(metal::mix(share, value_scale_band(scale, share).share, fill_share)));
    const half4 line = ink * half(coverage);
    return source_over(fill, line) * source.a;
}
