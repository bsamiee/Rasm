#include <metal_stdlib>

#include "compute_shader_types.h"
#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/msl/optics.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void particle_step(device rasm_particle_state* const particles [[buffer(0)]], constant rasm_particle_uniforms& uniforms [[buffer(1)]], const uint id [[thread_position_in_grid]]) {
    const rasm_particle_state state = particles[id];
    const float dt = metal::max(uniforms.delta_time, 0.0F);
    const float3 draw = unit_draws(pcg3d(uint3(id, uniforms.seed, state.seed)));
    const float life = state.life - dt / (1.0F + 2.0F * draw.x);
    const bool spawned = state.active == 0U || life <= 0.0F;
    const float2 velocity = (state.position_velocity.zw + uniforms.gravity.xy * dt) * metal::exp(-metal::max(uniforms.damping, 0.0F) * dt);
    const float4 drifted = float4(state.position_velocity.xy + velocity * dt, velocity);
    const float4 scattered = float4(uniforms.bounds.xy, float2(0.0F)) + (draw.xyyz - 0.5F) * float4(uniforms.bounds.zw, float2(20.0F));
    const float4 motion = metal::select(drifted, scattered, bool4(spawned));
    const float2 half_extent = 0.5F * uniforms.bounds.zw;
    const float2 delta = motion.xy - uniforms.bounds.xy;
    const bool2 crossed = metal::abs(delta) > half_extent;
    const float4 reflected = float4(uniforms.bounds.xy + metal::clamp(delta, -half_extent, half_extent), -motion.zw);
    particles[id] = rasm_particle_state{
        metal::select(motion, reflected, crossed.xyxy),
        state.color,
        metal::select(life, 1.0F, spawned),
        state.size,
        metal::select(state.active, 1U, spawned),
        state.seed + uint(spawned),
    };
}

[[kernel]] void particle_render(metal::texture2d<half, metal::access::write> output [[texture(0)]],
                                const device rasm_particle_state* const particles [[buffer(0)]],
                                constant rasm_particle_uniforms& uniforms [[buffer(1)]],
                                const uint2 gid [[thread_position_in_grid]],
                                const uint2 local [[thread_position_in_threadgroup]],
                                const uint2 group_size [[threads_per_threadgroup]]) {
    constexpr uint tile_cap = 64U;
    threadgroup rasm_particle_state tile[tile_cap];
    const float2 pixel = float2(gid) + 0.5F;
    const auto fold = [](const auto& self, const float4 sum, const uint3 span, const auto& step) -> float4 {
        return span.x < span.y ? self(self, step(sum, span.x), uint3(span.x + span.z, span.yz), step) : sum;
    };
    const auto splatted = [&](const float4 sum, const uint slot) {
        const rasm_particle_state particle = tile[slot];
        const float reach = 2.0F * metal::max(particle.size, 1.5F);
        const float dist = metal::distance(pixel, particle.position_velocity.xy);
        const float life = metal::saturate(particle.life);
        const float weight = (1.0F - metal::smoothstep(0.0F, reach, dist)) * life * particle.color.a;
        const bool lit = particle.active != 0U && life > 0.0F && dist < reach;
        return lit ? float4(sum.rgb + particle.color.rgb * foil_interference(particle.color.a, life * 0.25F) * weight, metal::max(sum.a, weight)) : sum;
    };
    const float4 light = fold(fold, float4(0.0F), uint3(0U, uniforms.particle_count, tile_cap), [&](const float4 sum, const uint base) {
        const uint chunk = metal::min(tile_cap, uniforms.particle_count - base);
        const float4 loaded = fold(fold, sum, uint3(local.y * group_size.x + local.x, chunk, group_size.x * group_size.y), [&](const float4 held, const uint slot) {
            tile[slot] = particles[base + slot];
            return held;
        });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        const float4 drawn = fold(fold, loaded, uint3(0U, chunk, 1U), splatted);
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        return drawn;
    });
    output.write(half4(half3(metal::max(light.rgb, 0.0F)), half(metal::saturate(light.a))), gid);
}
