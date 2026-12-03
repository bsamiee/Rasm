#include <metal_stdlib>

#include "StudioLighting.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void reference_scene(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                metal::texture2d<float, metal::access::read> highlights [[texture(1)]],
                                constant ReferenceScene& parameters [[buffer(0)]],
                                const uint2 position [[thread_position_in_grid]]) {
    const float2 point = ((2.0F * float2(position) + 1.0F) / float2(output.get_width(), output.get_height()) - 1.0F) * float2(1.0F, -1.0F);
    float3 light = (parameters.Level + metal::max(metal::dot(point + 1.0F, float2(parameters.Gradient)) / 2.0F, 0.0F)) * float3(parameters.Tint);
    for (uint highlight = 0; highlight < parameters.Highlights; ++highlight) {
        const float4 shape = highlights.read(uint2(2 * highlight, 0));
        light += metal::exp(-metal::distance_squared(point, shape.xy) * shape.z) * shape.w * highlights.read(uint2(2 * highlight + 1, 0)).rgb;
    }
    const float banded = parameters.Blinds > 0.0F && metal::sinpi(point.y * parameters.Blinds) <= 0.0F ? 0.45F : 1.0F;
    const float radius = metal::length(point);
    const float rimmed = metal::pow(metal::clamp(radius - 0.5F, 0.0F, 1.0F), 1.4F) * parameters.Rim;
    output.write(float4((light * banded + rimmed) * (1.0F - metal::min(radius * radius, 1.0F) * parameters.Vignette), 1.0F), position);
}
