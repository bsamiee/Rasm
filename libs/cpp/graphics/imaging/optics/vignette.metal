#include <metal_stdlib>

#include "graphics/imaging/optics/vignette.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/projections.h"

#pragma METAL fp math_mode(relaxed)

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename Parameters, typename Coverage>
inline auto pulled(const float4 color, const Parameters parameters, const Coverage coverage) -> float4 {
    const float amount = parameters.alpha == 0.0F ? 0.0F : parameters.alpha * coverage();
    const auto tinted = [&] {
        const float3 tint = color.a == 0.0F ? float3(0.0F) : parameters.color.read(uint2(0U)).rgb * color.a;
        return float4(amount == 1.0F ? tint : metal::mix(color.rgb, tint, amount), color.a);
    };
    return amount == 0.0F ? color : tinted();
}

}

[[stitchable]] auto pull_illumination(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Pull_illumination_parameters parameters = parameters_of<Pull_illumination_parameters>(step);
    return pulled(color, parameters, [&] {
        const float lit = illumination(parameters.lens, float2(position) + 0.5F);
        return metal::isfinite(lit) ? 1.0F - lit : 0.0F;
    });
}

[[stitchable]] auto pull_coverage(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Pull_coverage_parameters parameters = parameters_of<Pull_coverage_parameters>(step);
    return pulled(color, parameters, [&] {
        const Field_sample field = field_sample(payload_after<Pull_coverage_parameters>(step), parameters.program, float2(position) + 0.5F);
        return 1.0F - field_coverage(field.distance, parameters.band);
    });
}
