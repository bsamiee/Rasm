#include <metal_stdlib>

#include "graphics/imaging/lens/vignetting.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename Record, typename Cover>
inline auto darkened(const float4 color, const Record record, const Cover cover) -> float4 {
    const float amount = record.opacity > 0.0F ? record.opacity * cover() : 0.0F;
    return amount > 0.0F ? vignetted(color, record.color.read(uint2(0U)).rgb, amount, record.highlights) : color;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[stitchable]] auto lens_vignette(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Lens_vignette record = parameters_of<Lens_vignette>(step);
    return darkened(color, record, [&] { return 1.0F - lens_illumination(record.lens, float2(position) + 0.5F, record.strength); });
}

[[stitchable]] auto shape_vignette(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Shape_vignette record = parameters_of<Shape_vignette>(step);
    return darkened(color, record, [&] { return 1.0F - field_coverage(field_sample(payload_after<Shape_vignette>(step), record.program, float2(position) + 0.5F), 0.0F, record.falloff); });
}
