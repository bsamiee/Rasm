#include <metal_stdlib>

#include "compute_shader_types.h"
#include "metal/shaders/shared/msl/optics.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void field_reaction_diffusion(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                         metal::texture2d<float, metal::access::read> input [[texture(1)]],
                                         constant rasm_reaction_diffusion_uniforms& uniforms [[buffer(0)]],
                                         const uint2 gid [[thread_position_in_grid]]) {
    const uint width = output.get_width();
    const uint height = output.get_height();
    if (gid.x >= width || gid.y >= height) {
        return;
    }
    const int2 pos = int2(gid);
    const int2 max_pos = int2(int(width) - 1, int(height) - 1);
    const auto fetch = [&](const int dx, const int dy) -> float2 {
        const uint2 clamped = uint2(metal::clamp(pos + int2(dx, dy), int2(0), max_pos));
        return input.read(clamped).xy;
    };

    const float2 center = fetch(0, 0);
    const float2 laplacian = 0.2F * (fetch(-1, 0) + fetch(1, 0) + fetch(0, -1) + fetch(0, 1)) + 0.05F * (fetch(-1, -1) + fetch(1, -1) + fetch(-1, 1) + fetch(1, 1)) - center;

    const float feed = metal::clamp(uniforms.feed_rate, 0.01F, 0.1F);
    const float kill = metal::clamp(uniforms.kill_rate, 0.03F, 0.08F);
    const float dt = metal::clamp(uniforms.delta_time, 0.1F, 1.0F);
    const float uvv = center.x * center.y * center.y;
    const float next_u = metal::saturate(center.x + (uniforms.diffusion_a * laplacian.x - uvv + feed * (1.0F - center.x)) * dt);
    const float next_v = metal::saturate(center.y + (uniforms.diffusion_b * laplacian.y + uvv - (feed + kill) * center.y) * dt);
    output.write(float4(next_u, next_v, 0.0F, 1.0F), gid);
}

[[kernel]] void
field_procedural_plasma(metal::texture2d<half, metal::access::write> output [[texture(0)]], constant rasm_plasma_uniforms& uniforms [[buffer(0)]], const uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= output.get_width() || gid.y >= output.get_height()) {
        return;
    }
    const float2 extent = float2(output.get_width(), output.get_height());
    const float2 uv = (float2(gid) + 0.5F) / extent;
    const float freq = metal::max(uniforms.frequency, 1.0F);
    const float phase = uniforms.time * uniforms.speed;
    const float wave = metal::sin(uv.x * freq + phase) + metal::cos(uv.y * freq - phase * 0.7F) + metal::sin((uv.x + uv.y) * (0.8F * freq) + phase * 1.3F);
    const float3 color = foil_interference(wave * 0.18F, uniforms.intensity * 0.1F);
    output.write(half4(half3(color), half(1.0H)), gid);
}
