#include <metal_stdlib>

#include "effects.h"
#include "graphics/shading/optics.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void field_procedural_plasma(metal::texture2d<half, metal::access::write> output [[texture(0)]],
                                        constant rasm_plasma_uniforms& uniforms [[buffer(0)]],
                                        const uint2 gid [[thread_position_in_grid]],
                                        const uint2 grid [[threads_per_grid]]) {
#pragma METAL fp math_mode(fast)
    const float2 t = (float2(gid) + 0.5F) * (metal::max(uniforms.frequency, 1.0F) / float2(grid));
    const float3 angle = uniforms.time * uniforms.speed * float3(1.0F, -0.7F, 1.3F) + float3(0.0F, M_PI_2_F, 0.0F) + float3(t, 0.8F * (t.x + t.y));
    const half3 color = foil_interference(half(metal::dot(metal::fast::sin(angle), float3(0.18F))), half(uniforms.intensity * 0.1F));
    output.write(half4(color, 1.0H), gid);
}
