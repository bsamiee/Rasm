#include <metal_stdlib>

#include "metal/shaders/compute/analysis/studio_lighting.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void reference_scene(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                metal::texture2d<float, metal::access::read> highlights [[texture(1)]],
                                constant Reference_scene& parameters [[buffer(0)]],
                                constant rasm_metal_grid_origin& origin [[buffer(1)]],
                                const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float2 point = device_point(position, float2(output.get_width(), output.get_height()));
    const uint count = highlights.get_width() / 2U;
    const auto lit = [&](const auto& self, const float3 light, const uint index) -> float3 {
        const float4 shape = highlights.read(uint2(2U * index, 0U));
        const float glow = metal::fast::exp(-metal::distance_squared(point, shape.xy) * shape.z) * shape.w;
        const float3 next = metal::fma(float3(glow), highlights.read(uint2(2U * index + 1U, 0U)).rgb, light);
        return index + 1U < count ? self(self, next, index + 1U) : next;
    };
    const float3 ambient = (parameters.level + metal::max(metal::dot(point + 1.0F, float2(parameters.gradient)) / 2.0F, 0.0F)) * float3(parameters.tint);
    const float3 light = count > 0U ? lit(lit, ambient, 0U) : ambient;
    const float cycle = point.y * parameters.blinds;
    const float phase = cycle - 2.0F * metal::floor(cycle / 2.0F);
    const float banded = parameters.blinds > 0.0F && (phase >= 1.0F || phase <= 0.0F) ? 0.45F : 1.0F;
    const float radius_squared = metal::dot(point, point);
    const float rim = parameters.rim == 0.0F ? 0.0F : metal::fast::powr(metal::saturate(metal::sqrt(radius_squared) - 0.5F), 1.4F) * parameters.rim;
    const float vignette = 1.0F - metal::min(radius_squared, 1.0F) * parameters.vignette;
    output.write(float4((light * banded + rim) * vignette, 1.0F), position);
}
