#include "materials/backdrop.h"
#include "surface.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[stitchable]] half4 generated_backdrop(const float2 position, const half4 canvas, const float4 bounds, const device float* const values, const int count, const half4 gray, const half4 red) {
    const Surface_words words{values};
    const float width = swiftui_pixel_width(position);
    const auto rendered = [&]() {
        const Backdrop backdrop = backdrop_at(words, position - bounds.xy, bounds.zw, width);
        const float4 color = backdrop_color(backdrop.kind(), backdrop);
        return half4(premultiply(float4(display_encoded(color.rgb, swiftui_display_encoding(gray, red)), color.a * float(canvas.a))));
    };
    return count >= 28 ? rendered() : canvas;
}
