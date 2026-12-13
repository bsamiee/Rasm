#include <metal_stdlib>

#include "graphics/effects/effects.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/optics.h"
#include "simulation/particle_flow.h"

#pragma METAL fp math_mode(relaxed)

// --- [TYPES] ---------------------------------------------------------------------------

enum class Particle_emitter : uint {
    box,
    ellipse,
    ring,
    point,
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constant uint particle_emitter_shape [[function_constant(0)]];
constant uint particle_subemitters [[function_constant(1)]];
constant float particle_curl_strength [[function_constant(2)]];
constant float particle_curl_scale [[function_constant(3)]];
constant float particle_vortex_strength [[function_constant(4)]];
constant float particle_boids_radius [[function_constant(5)]];
constant float particle_boids_separation [[function_constant(6)]];
constant float particle_boids_alignment [[function_constant(7)]];
constant float particle_boids_cohesion [[function_constant(8)]];
constant float particle_velocity_stretch [[function_constant(9)]];
constant float particle_tumble [[function_constant(10)]];

// --- [MODELS] --------------------------------------------------------------------------

struct Particle_vertex_out {
    float4 position [[position]];
    float2 local;
    half4 color [[flat]];
};

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

static inline auto particle_life(const shader_particle_state state, const float dt, const float3 draw) -> float { return state.life - dt / (1.0F + 2.0F * draw.x); }

static inline auto particle_spawn_offset(const float3 draw, const Particle_emitter shape) -> float2 {
    const float2 radial = float2(metal::cospi(2.0F * draw.x), metal::sinpi(2.0F * draw.x));
    switch (shape) {
    case Particle_emitter::box:
        return 2.0F * draw.xy - 1.0F;
    case Particle_emitter::ellipse:
        return radial * metal::sqrt(draw.y);
    case Particle_emitter::ring:
        return radial;
    case Particle_emitter::point:
        return float2(0.0F);
    }
    return float2(0.0F);
}

static inline auto particle_tumble_quad(const float2 local, const float3 angles) -> float2 {
    const float3 c = metal::cos(angles);
    const float3 s = metal::sin(angles);
    const float2 pitched = float2(c.x * local.x, c.y * local.y + s.x * s.y * local.x);
    return float2(c.z * pitched.x - s.z * pitched.y, s.z * pitched.x + c.z * pitched.y);
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void particle_step(const device shader_particle_state* const previous [[buffer(0)]],
    constant shader_particle_uniforms& uniforms [[buffer(1)]],
    device uint* const alive_indices [[buffer(2)]],
    device metal::atomic_uint* const indirect [[buffer(3)]],
    device shader_particle_state* const particles [[buffer(4)]],
    const uint id [[thread_position_in_grid]],
    const uint count [[threads_per_grid]]) {
    const shader_particle_state state = previous[id];
    const float dt = metal::max(uniforms.delta_time, 0.0F);
    const auto draw_at = [&](const uint index, const uint seed) { return unit_draws(pcg(uint3(index, uniforms.seed, seed))); };
    const float3 draw = draw_at(id, state.seed);
    const float life = particle_life(state, dt, draw);
    const uint children = is_function_constant_defined(particle_subemitters) ? particle_subemitters : 0U;
    const uint stride = 1U + metal::min(children, count - 1U);
    const uint primary_count = count / stride + uint(count % stride != 0U);
    const bool child = id >= primary_count;
    const bool expired = state.active == 0U || life <= 0.0F;
    const auto subemit = [&] {
        const uint parent_id = (id - primary_count) % primary_count;
        const shader_particle_state parent = previous[parent_id];
        return parent.active != 0U && particle_life(parent, dt, draw_at(parent_id, parent.seed)) <= 0.0F;
    };
    const bool spawned = expired && (!child || subemit());
    const bool alive = spawned || !expired;
    const float2 half_extent = 0.5F * uniforms.bounds.zw;
    const float curl_strength = is_function_constant_defined(particle_curl_strength) ? particle_curl_strength : 0.0F;
    const float curl_scale = is_function_constant_defined(particle_curl_scale) ? metal::max(particle_curl_scale, 1.0F) : metal::max(metal::min(half_extent.x, half_extent.y), 1.0F);
    const float vortex_strength = is_function_constant_defined(particle_vortex_strength) ? particle_vortex_strength : 0.0F;
    const float radius = is_function_constant_defined(particle_boids_radius) ? particle_boids_radius : 0.0F;
    const float3 weights = float3(is_function_constant_defined(particle_boids_separation) ? particle_boids_separation : 0.0F,
        is_function_constant_defined(particle_boids_alignment) ? particle_boids_alignment : 0.0F,
        is_function_constant_defined(particle_boids_cohesion) ? particle_boids_cohesion : 0.0F);
    const auto boids = [&](const float4 motion) {
        const auto contribution = [&](const uint index) {
            const device shader_particle_state& other = previous[index];
            const float2 delta = other.position_velocity.xy - motion.xy;
            const float distance_sq = metal::dot(delta, delta);
            const bool neighbor = id != index && other.active != 0U && other.life > 0.0F && distance_sq < radius * radius;
            const float2 separation = -delta / metal::max(distance_sq, 1.0F);
            return neighbor ? metal::float2x4(float4(delta, other.position_velocity.zw - motion.zw), float4(separation, 1.0F, 0.0F)) : metal::float2x4(float4(0.0F), float4(0.0F));
        };
        const auto fold = [&](const auto& self, const uint index, const metal::float2x4 sum) -> metal::float2x4 { return index == count ? sum : self(self, index + 1U, sum + contribution(index)); };
        const metal::float2x4 sum = fold(fold, 0U, metal::float2x4(float4(0.0F), float4(0.0F)));
        return (weights.x * sum[1].xy + weights.y * sum[0].zw + weights.z * sum[0].xy) / metal::max(sum[1].z, 1.0F);
    };
    const auto advect = [&] {
        const float2 p = state.position_velocity.xy;
        const float2 radial = p - uniforms.bounds.xy;
        const float2 curl = curl_strength != 0.0F ? curl_strength * particle_curl(p, curl_scale, uniforms.seed) : float2(0.0F);
        const float2 vortex = vortex_strength * float2(-radial.y, radial.x);
        const float2 flock = radius > 0.0F && metal::any(weights != 0.0F) ? boids(state.position_velocity) : float2(0.0F);
        const float2 velocity = (state.position_velocity.zw + (uniforms.gravity.xy + curl + vortex + flock) * dt) * metal::exp(-metal::max(uniforms.damping, 0.0F) * dt);
        return float4(p + velocity * dt, velocity);
    };
    const auto emit = [&] {
        const Particle_emitter shape = is_function_constant_defined(particle_emitter_shape) ? static_cast<Particle_emitter>(particle_emitter_shape) : Particle_emitter::box;
        const float2 impulse = (draw.yz - 0.5F) * 20.0F;
        return child ? previous[(id - primary_count) % primary_count].position_velocity + float4(0.0F, 0.0F, impulse)
                     : float4(uniforms.bounds.xy + half_extent * particle_spawn_offset(draw, shape), impulse);
    };
    const float4 motion = spawned ? emit() : expired || dt == 0.0F ? state.position_velocity : advect();
    const float2 delta = motion.xy - uniforms.bounds.xy;
    const bool2 crossed = metal::abs(delta) > half_extent;
    const float4 reflected = float4(uniforms.bounds.xy + metal::clamp(delta, -half_extent, half_extent), -motion.zw);
    particles[id] = shader_particle_state{metal::select(motion, reflected, crossed.xyxy), state.color, spawned ? 1.0F : metal::max(life, 0.0F), state.size, uint(alive), state.seed + uint(spawned)};
    const uint kept = uint(alive);
    const uint total = metal::simd_sum(kept);
    const uint rank = metal::simd_prefix_exclusive_sum(kept);
    const uint base = metal::simd_broadcast_first(metal::simd_is_first() && total != 0U ? metal::atomic_fetch_add_explicit(indirect + 1, total, metal::memory_order_relaxed) : 0U);
    if (alive) {
        alive_indices[base + rank] = id;
    }
}

static inline auto particle_vertex_value(const shader_particle_state state, const float2 target_extent, const uint2 indices) -> Particle_vertex_out {
    const auto [id, vertex_id] = indices;
    const float2 local = 2.0F * float2(vertex_id & 1U, vertex_id >> 1U) - 1.0F;
    const float life = metal::saturate(state.life);
    const float stretch = is_function_constant_defined(particle_velocity_stretch) ? metal::max(particle_velocity_stretch, 0.0F) : 0.0F;
    const float tumble = is_function_constant_defined(particle_tumble) ? particle_tumble : 0.0F;
    const float3 random = unit_draws(pcg(uint3(id, state.seed, 0U)));
    const float3 angles = (2.0F * random - 1.0F) * tumble * (1.0F - life);
    const float radius = 2.0F * metal::max(state.size, 1.5F);
    const float2 tumbled = particle_tumble_quad(local, angles);
    const float2 velocity = state.position_velocity.zw;
    const float2 axis = safe_normalize(velocity);
    const float2 stretched = tumbled + axis * metal::dot(tumbled, axis) * metal::length(velocity) * stretch;
    const float2 pixel = state.position_velocity.xy + radius * stretched;
    const float2 clip = (pixel * (2.0F / target_extent) - 1.0F) * float2(1.0F, -1.0F);
    const half alpha = half(metal::saturate(life * state.color.a));
    return {float4(clip, 0.0F, 1.0F), local, half4(half3(state.color.rgb) * alpha, alpha)};
}

[[vertex]] auto particle_vertex(const device shader_particle_state* const particles [[buffer(0)]],
    constant float2& target_extent [[buffer(1)]],
    const device uint* const alive_indices [[buffer(2)]],
    const uint vertex_id [[vertex_id]],
    const uint instance_id [[instance_id]]) -> Particle_vertex_out {
    const uint id = alive_indices[instance_id];
    return particle_vertex_value(particles[id], target_extent, uint2(id, vertex_id));
}

[[vertex]] auto particle_palette_vertex(const device shader_particle_state* const particles [[buffer(0)]],
    constant float2& target_extent [[buffer(1)]],
    const device uint* const alive_indices [[buffer(2)]],
    const device float4* const palette [[buffer(3)]],
    const device uint2* const ramps [[buffer(4)]],
    constant uint& ramp_count [[buffer(5)]],
    const uint vertex_id [[vertex_id]],
    const uint instance_id [[instance_id]]) -> Particle_vertex_out {
    const uint id = alive_indices[instance_id];
    const shader_particle_state state = particles[id];
    const uint2 range = ramps[id % ramp_count];
    const float progress = (1.0F - metal::saturate(state.life)) * float(range.y - 1U);
    const uint lower = uint(progress);
    const uint upper = metal::min(lower + 1U, range.y - 1U);
    const float4 color = metal::mix(palette[range.x + lower], palette[range.x + upper], metal::fract(progress));
    return particle_vertex_value({state.position_velocity, color, state.life, state.size, state.active, state.seed}, target_extent, uint2(id, vertex_id));
}

[[fragment]] auto particle_fragment(const Particle_vertex_out in [[stage_in]]) -> half4 {
    const half weight = 1.0H - half(metal::smoothstep(0.0F, 1.0F, metal::length(in.local)));
    return in.color * weight;
}
