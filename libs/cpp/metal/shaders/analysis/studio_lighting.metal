#include <metal_stdlib>

#include "metal/shaders/analysis/studio_lighting.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void reference_scene(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                metal::texture2d<float, metal::access::read> highlights [[texture(1)]],
                                constant Reference_scene& parameters [[buffer(0)]],
                                constant rasm_metal_grid_origin& origin [[buffer(1)]],
                                const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float2 point = ((2.0F * float2(position) + 1.0F) / float2(output.get_width(), output.get_height()) - 1.0F) * float2(1.0F, -1.0F);
    float3 light = (parameters.level + metal::max(metal::dot(point + 1.0F, float2(parameters.gradient)) / 2.0F, 0.0F)) * float3(parameters.tint);
    for (uint highlight = 0; highlight < parameters.highlights; ++highlight) {
        const uint entry = 2U * highlight;
        const float4 shape = highlights.read(uint2(entry, 0));
        light += metal::exp(-metal::distance_squared(point, shape.xy) * shape.z) * shape.w * highlights.read(uint2(entry + 1U, 0)).rgb;
    }
    const float banded = parameters.blinds > 0.0F && metal::sinpi(point.y * parameters.blinds) <= 0.0F ? 0.45F : 1.0F;
    const float radius_squared = metal::dot(point, point);
    const float rim = parameters.rim == 0.0F ? 0.0F : metal::pow(metal::saturate(metal::sqrt(radius_squared) - 0.5F), 1.4F) * parameters.rim;
    const float vignette = 1.0F - metal::min(radius_squared, 1.0F) * parameters.vignette;
    output.write(float4((light * banded + rim) * vignette, 1.0F), position);
}
