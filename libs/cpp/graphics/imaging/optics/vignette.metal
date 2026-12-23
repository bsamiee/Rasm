#include <metal_stdlib>

#include "graphics/imaging/optics/vignette.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/projections.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename Parameters, typename Coverage>
inline auto pulled(const float4 color, const device uchar* const step, const Coverage coverage) -> float4 {
    const auto parameters = parameters_of<Parameters>(step);
    const float amount = parameters.alpha == 0.0F ? 0.0F : parameters.alpha * coverage(parameters);
    return amount == 0.0F ? color : vignette_pull(color, float4(parameters.color.read(uint2(0U)).rgb, amount), parameters.highlights);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[stitchable]] auto pull_illumination(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    return pulled<Pull_illumination_parameters>(color, step, [&](const auto& parameters) {
        const float3 sight = direction(parameters.lens, window_of(parameters.lens), float2(position) + 0.5F);
        return vignette_natural(float3(sight.xy, -sight.z), parameters.reach);
    });
}

[[stitchable]] auto pull_coverage(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    return pulled<Pull_coverage_parameters>(color, step, [&](const auto& parameters) {
        const Field_sample field = field_sample(payload_after<Pull_coverage_parameters>(step), parameters.program, float2(position) + 0.5F);
        return 1.0F - field_coverage(field, 0.0F, parameters.band);
    });
}
