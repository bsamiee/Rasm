#include <metal_stdlib>

#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/parameter.h"
#include "vignetting.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[stitchable]] auto lens_vignette(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Lens_vignette vignette = parameters_of<Lens_vignette>(step);
    return lens_vignette_from(color, shading::sample_position(position), vignette, vignette.color);
}

[[stitchable]] auto shape_vignette(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Shape_vignette vignette = parameters_of<Shape_vignette>(step);
    const auto darkened = [&] {
        const float inside = shape_coverage(shape_sample(Shape_program{payload_after<Shape_vignette>(step), vignette.program}, shading::sample_position(position)), 0.0F, vignette.falloff);
        return vignetted(color, vignette.color.read(uint2(0U)).rgb, vignette.opacity * (1.0F - inside), vignette.highlights);
    };
    return vignette.opacity > 0.0F ? darkened() : color;
}
