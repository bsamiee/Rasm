#include <metal_stdlib>

#include "burst_uniforms.hpp"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Burst_point {
    float4 position [[position]];
    float size [[point_size]];
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[vertex]] auto rhino_widget_burst_vertex(const uint index [[vertex_id]], constant rhino_widget_burst_uniforms& uniforms [[buffer(0)]]) -> Burst_point {
    const float2 draw = unit_draws(pcg(uint3(index, uniforms.seed, 0U))).xy;
    const float speed = metal::sqrt(draw.y);
    const float elapsed = uniforms.progress;
    const float2 offset = bearing(draw.x * math_tau) * speed * elapsed * (2.0F - elapsed) - float2(0.0F, elapsed * elapsed);
    return Burst_point{float4(uniforms.center + uniforms.extent * offset, 0.0F, 1.0F), (1.0F + (1.0F - elapsed) * speed * uniforms.swelling) * uniforms.point_size};
}

[[fragment]] auto rhino_widget_burst_fragment(const float2 point [[point_coord]], constant rhino_widget_burst_uniforms& uniforms [[buffer(0)]]) -> float4 {
    return uniforms.color * (1.0F - smootherstep(uniforms.solid, 1.0F, 2.0F * metal::distance(point, float2(0.5F))));
}
