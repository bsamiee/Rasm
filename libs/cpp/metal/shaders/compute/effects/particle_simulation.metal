#include <metal_stdlib>

#include "compute_shader_types.h"
#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/msl/math.h"
#include "metal/shaders/shared/msl/optics.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void particle_step(device rasm_particle_state* const particles [[buffer(0)]], constant rasm_particle_uniforms& uniforms [[buffer(1)]], const uint id [[thread_position_in_grid]]) {
    if (id >= uniforms.particle_count) {
        return;
    }
    rasm_particle_state state = particles[id];
    const float dt = metal::max(uniforms.delta_time, 0.0F);
    float2 pos = state.position_velocity.xy;
    float2 vel = state.position_velocity.zw;
    const float3 draw = unit_draws(pcg3d(uint3(id, uniforms.seed, state.seed)));
    const float lifespan = 1.0F + 2.0F * draw.x;
    float life = state.life - safe_div(dt, lifespan);

    if (state.active == 0U || life <= 0.0F) {
        pos = uniforms.bounds.xy + (draw.xy - 0.5F) * uniforms.bounds.zw;
        vel = (draw.yz - 0.5F) * 20.0F;
        life = 1.0F;
        state.active = 1U;
        state.seed += 1U;
    } else {
        const float decay = metal::exp(-metal::max(uniforms.damping, 0.0F) * dt);
        vel = (vel + uniforms.gravity.xy * dt) * decay;
        pos += vel * dt;
    }

    const float2 half_extent = 0.5F * uniforms.bounds.zw;
    const float2 delta = pos - uniforms.bounds.xy;
    if (metal::abs(delta.x) > half_extent.x) {
        vel.x = -vel.x;
        pos.x = uniforms.bounds.xy.x + metal::clamp(delta.x, -half_extent.x, half_extent.x);
    }
    if (metal::abs(delta.y) > half_extent.y) {
        vel.y = -vel.y;
        pos.y = uniforms.bounds.xy.y + metal::clamp(delta.y, -half_extent.y, half_extent.y);
    }

    state.position_velocity = float4(pos, vel);
    state.life = life;
    particles[id] = state;
}

[[kernel]] void particle_render(metal::texture2d<half, metal::access::write> output [[texture(0)]],
                                const device rasm_particle_state* const particles [[buffer(0)]],
                                constant rasm_particle_uniforms& uniforms [[buffer(1)]],
                                const uint2 gid [[thread_position_in_grid]],
                                const uint2 local [[thread_position_in_threadgroup]],
                                const uint2 group_size [[threads_per_threadgroup]]) {
    constexpr uint tile_cap = 64U;
    threadgroup rasm_particle_state tile[tile_cap];
    const bool inside = gid.x < output.get_width() && gid.y < output.get_height();
    const float2 pixel = float2(gid) + 0.5F;
    const uint lane = local.y * group_size.x + local.x;
    const uint threads = group_size.x * group_size.y;
    const uint total = uniforms.particle_count;

    float3 accum = float3(0.0F);
    float alpha = 0.0F;
    for (uint base = 0U; base < total; base += tile_cap) {
        const uint chunk = metal::min(tile_cap, total - base);
        for (uint slot = lane; slot < chunk; slot += threads) {
            tile[slot] = particles[base + slot];
        }
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        if (inside) {
            for (uint slot = 0U; slot < chunk; ++slot) {
                const rasm_particle_state p = tile[slot];
                if (p.active == 0U || p.life <= 0.0F) {
                    continue;
                }
                const float dist = metal::length(pixel - p.position_velocity.xy);
                const float radius = metal::max(p.size, 1.5F);
                if (dist < radius * 2.0F) {
                    const float life = metal::saturate(p.life);
                    const float w = (1.0F - metal::smoothstep(0.0F, radius * 2.0F, dist)) * life * p.color.a;
                    const float3 tint = p.color.rgb * foil_interference(p.color.a, life * 0.25F);
                    accum += tint * w;
                    alpha = metal::max(alpha, w);
                }
            }
        }
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    }
    if (inside) {
        output.write(half4(half3(metal::max(accum, 0.0F)), half(metal::saturate(alpha))), gid);
    }
}
