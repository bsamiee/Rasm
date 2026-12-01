#include <metal_stdlib>

#include "Lighting.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void reference_scene(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                metal::texture2d<float, metal::access::read> highlights [[texture(1)]],
                                constant ReferenceScene& parameters [[buffer(0)]],
                                const uint2 position [[thread_position_in_grid]]) {
    const float2 point = ((2.0f * float2(position) + 1.0f) / float2(output.get_width(), output.get_height()) - 1.0f) * float2(1.0f, -1.0f);
    float3 light = (parameters.Level + metal::max(metal::dot(point + 1.0f, float2(parameters.Gradient)) / 2.0f, 0.0f)) * float3(parameters.Tint);
    for (uint highlight = 0; highlight < parameters.Highlights; ++highlight) {
        const float4 shape = highlights.read(uint2(2 * highlight, 0));
        light += metal::exp(-metal::distance_squared(point, shape.xy) * shape.z) * shape.w * highlights.read(uint2(2 * highlight + 1, 0)).rgb;
    }
    const float banded = parameters.Blinds > 0.0f && metal::sinpi(point.y * parameters.Blinds) <= 0.0f ? 0.45f : 1.0f;
    const float radius = metal::length(point);
    const float rimmed = metal::pow(metal::clamp(radius - 0.5f, 0.0f, 1.0f), 1.4f) * parameters.Rim;
    output.write(float4((light * banded + rimmed) * (1.0f - metal::min(radius * radius, 1.0f) * parameters.Vignette), 1.0f), position);
}
