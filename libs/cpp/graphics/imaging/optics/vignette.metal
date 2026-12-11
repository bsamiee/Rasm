#include "graphics/imaging/optics/vignette.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/projections.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto pulled(const float4 color, const rasm_metal_table_texture tint_table, const float amount) -> float4 {
    const float3 tint = metal::select(tint_table.read(uint2(0)).rgb * color.a, float3(0.0F), bool3(color.a == 0.0F));
    const float3 mixed = metal::select(metal::mix(color.rgb, tint, amount), tint, bool3(amount == 1.0F));
    return float4(metal::select(mixed, color.rgb, bool3(amount == 0.0F)), color.a);
}

}

[[stitchable]] auto pull_illumination(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Pull_illumination_parameters parameters = parameters_of<Pull_illumination_parameters>(step);
    const Optional<float> lit = illumination(parameters.lens, float2(position) + 0.5F);
    return pulled(color, parameters.color, parameters.alpha * metal::select(0.0F, 1.0F - lit.value, lit.has_value));
}

[[stitchable]] auto pull_coverage(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Pull_coverage_parameters parameters = parameters_of<Pull_coverage_parameters>(step);
    const auto uncovered = [=] { return 1.0F - field_coverage(field_sample(payload_after<Pull_coverage_parameters>(step), parameters.program, float2(position) + 0.5F).distance, parameters.band); };
    return pulled(color, parameters.color, parameters.alpha == 0.0F ? 0.0F : parameters.alpha * uncovered());
}
