#include <metal_stdlib>

#include "compute_shader_types.h"
#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/msl/optics.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void particle_step(device rasm_particle_state* const particles [[buffer(0)]], constant rasm_particle_uniforms& uniforms [[buffer(1)]], const uint id [[thread_position_in_grid]]) {
    const rasm_particle_state state = particles[id];
    const float dt = metal::max(uniforms.delta_time, 0.0F);
    const float3 draw = unit_draws(pcg(uint3(id, uniforms.seed, state.seed)));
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
                                const uint2 gid [[thread_position_in_grid]]) {
    constexpr float slack = 1.0F + 0x1p-12F;
    const float2 pixel = float2(gid) + 0.5F;
    const float2 low = float2(metal::simd_min(gid)) + 0.5F;
    const float2 high = float2(metal::simd_max(gid)) + 0.5F;
    const uint rank = metal::simd_prefix_exclusive_sum(1U);
    const uint width = metal::simd_sum(1U);
    const uint count = uniforms.particle_count;
    const auto reach = [](const rasm_particle_state particle) { return 2.0F * metal::max(particle.size, 1.5F); };
    const auto splatted = [&](const float4 sum, const rasm_particle_state particle) {
        const float radius = reach(particle);
        const float dist = metal::distance(pixel, particle.position_velocity.xy);
        const float life = metal::saturate(particle.life);
        const float weight = (1.0F - metal::smoothstep(0.0F, radius, dist)) * life * particle.color.a;
        const bool lit = particle.active != 0U && life > 0.0F && dist < radius;
        return lit ? float4(sum.rgb + particle.color.rgb * foil_interference(particle.color.a, life * 0.25F) * weight, metal::max(sum.a, weight)) : sum;
    };
    const auto drain = [&](const auto& self, const float4 sum, const metal::simd_vote::vote_t near, const uint index) -> float4 {
        return near != 0UL ? self(self, splatted(sum, particles[metal::simd_broadcast(index, ushort(metal::ctz(near)))]), near & (near - 1UL), index) : sum;
    };
    const auto culled = [&](const float4 sum, const uint index) {
        const rasm_particle_state particle = particles[metal::min(index, count - 1U)];
        const float2 center = particle.position_velocity.xy;
        const bool near = index < count && metal::distance(metal::clamp(center, low, high), center) < slack * reach(particle);
        return drain(drain, sum, static_cast<metal::simd_vote::vote_t>(metal::simd_ballot(near)), index);
    };
    const auto sweep = [&](const auto& self, const float4 sum, const uint base) -> float4 { return base < count ? self(self, culled(sum, base + rank), base + width) : sum; };
    const float4 light = sweep(sweep, float4(0.0F), 0U);
    output.write(half4(half3(metal::max(light.rgb, 0.0F)), half(metal::saturate(light.a))), gid);
}
