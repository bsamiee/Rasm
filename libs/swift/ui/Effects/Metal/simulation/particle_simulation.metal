#include <metal_stdlib>

#include "graphics/effects/effects.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/optics.h"
#include "simulation/cells.h"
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

constant bool particle_curls [[function_constant(0)]];
constant bool particle_flocks [[function_constant(1)]];

// --- [MODELS] --------------------------------------------------------------------------

struct Particle_emission {
    Particle_emitter shape;
    uint children;
};

struct Particle_forces {
    float curl_strength;
    float curl_scale;
    float vortex;
};

struct Particle_flock {
    float radius;
    float separation;
    float alignment;
    float cohesion;
    uint2 grid;
    float cell_size;
    float reserved;
};

struct Particle_vertex_out {
    float4 position [[position]];
    float2 local;
    half4 color [[flat]];
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto particle_life(const shader_particle_state state, const float dt, const float3 draw) -> float { return state.life - dt / (1.0F + 2.0F * draw.x); }

static inline auto particle_spawn_offset(const float3 draw, const Particle_emitter shape) -> float2 {
    const float reach = shape == Particle_emitter::ellipse ? metal::fast::sqrt(draw.y) : float(shape == Particle_emitter::ring);
    return shape == Particle_emitter::box ? 2.0F * draw.xy - 1.0F : reach * float2(metal::fast::cospi(2.0F * draw.x), metal::fast::sinpi(2.0F * draw.x));
}

static inline auto particle_tumble_quad(const float2 local, const float3 angles) -> float2 {
    const float3 c = metal::fast::cos(angles);
    const float3 s = metal::fast::sin(angles);
    return rotation(float2(c.z, s.z)) * float2(c.x * local.x, c.y * local.y + s.x * s.y * local.x);
}

static inline auto particle_flocking(const float4 motion, const device float4* const neighbors, const device uint* const offsets, const constant Particle_flock& flock) -> float2 {
    const int2 cell = int2(cell_at(motion.xy, flock.cell_size, flock.grid));
    const int2 last = int2(flock.grid) - 1;
    const auto pull = [&](const float4 other) {
        const float2 delta = other.xy - motion.xy;
        const float squared = metal::length_squared(delta);
        return squared < flock.radius * flock.radius ? float4(flock.alignment * (other.zw - motion.zw) + (flock.cohesion - flock.separation / metal::max(squared, 1.0F)) * delta, 1.0F, 0.0F)
                                                     : float4(0.0F);
    };
    const auto gathered = [&](const auto& self, const uint index, const uint end, const float4 sum) -> float4 { return index < end ? self(self, index + 1U, end, sum + pull(neighbors[index])) : sum; };
    const auto row = [&](const int step) __attribute__((always_inline)) {
        const int line = cell.y + step;
        const int2 low = metal::clamp(int2(cell.x - 1, line), int2(0), last);
        const uint base = uint(low.y) * flock.grid.x;
        const uint first = offsets[base + uint(low.x)];
        const uint end = line == low.y ? offsets[base + uint(metal::min(cell.x + 1, last.x)) + 1U] : first;
        return gathered(gathered, first, end, float4(0.0F));
    };
    const float4 total = row(-1) + row(0) + row(1);
    return total.xy / metal::max(total.z - 1.0F, 1.0F);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void particle_points(const device shader_particle_state* const particles [[buffer(0)]], device float2* const points [[buffer(1)]], const uint index [[thread_position_in_grid]]) {
    points[index] = particles[index].position_velocity.xy;
}

[[kernel]] void particle_neighbors(const device shader_particle_state* const particles [[buffer(0)]],
    const device uint* const ordered [[buffer(1)]],
    device float4* const neighbors [[buffer(2)]],
    const uint index [[thread_position_in_grid]]) {
    const device shader_particle_state& state = particles[ordered[index]];
    neighbors[index] = state.active != 0U && state.life > 0.0F ? state.position_velocity : float4(NAN);
}

[[kernel]] void particle_step(const device shader_particle_state* const previous [[buffer(0)]],
    constant shader_particle_uniforms& uniforms [[buffer(1)]],
    device uint* const alive_indices [[buffer(2)]],
    device metal::atomic_uint* const indirect [[buffer(3)]],
    device shader_particle_state* const particles [[buffer(4)]],
    constant Particle_emission& emission [[buffer(5)]],
    constant Particle_forces& forces [[buffer(6)]],
    constant Particle_flock& flock [[buffer(7)]],
    const device float4* const neighbors [[buffer(8)]],
    const device uint* const offsets [[buffer(9)]],
    const uint id [[thread_position_in_grid]],
    const uint count [[threads_per_grid]]) {
    const shader_particle_state state = previous[id];
    const float dt = metal::max(uniforms.delta_time, 0.0F);
    const auto draw_at = [&](const uint index, const uint seed) { return unit_draws(pcg(uint3(index, uniforms.seed, seed))); };
    const float3 draw = draw_at(id, state.seed);
    const float life = particle_life(state, dt, draw);
    const uint primary_count = (count - 1U) / (1U + metal::min(emission.children, count - 1U)) + 1U;
    const bool child = id >= primary_count;
    const bool expired = state.active == 0U || life <= 0.0F;
    const uint parent_id = child ? (id - primary_count) % primary_count : id;
    const auto subemit = [&] {
        const shader_particle_state parent = previous[parent_id];
        return parent.active != 0U && particle_life(parent, dt, draw_at(parent_id, parent.seed)) <= 0.0F;
    };
    const bool spawned = expired && (!child || subemit());
    const bool alive = spawned || !expired;
    const float2 half_extent = 0.5F * uniforms.bounds.zw;
    const auto advect = [&] {
        const float2 p = state.position_velocity.xy;
        const float2 radial = p - uniforms.bounds.xy;
        const float2 curl = is_function_constant_defined(particle_curls) && particle_curls ? forces.curl_strength * particle_curl(p, forces.curl_scale, uniforms.seed) : float2(0.0F);
        const float2 company = is_function_constant_defined(particle_flocks) && particle_flocks ? particle_flocking(state.position_velocity, neighbors, offsets, flock) : float2(0.0F);
        const float2 force = uniforms.gravity.xy + curl + forces.vortex * float2(-radial.y, radial.x) + company;
        const float2 velocity = (state.position_velocity.zw + force * dt) * metal::fast::exp(-metal::max(uniforms.damping, 0.0F) * dt);
        return float4(p + velocity * dt, velocity);
    };
    const auto emit = [&] {
        const float2 impulse = (draw.yz - 0.5F) * 20.0F;
        return child ? previous[parent_id].position_velocity + float4(0.0F, 0.0F, impulse) : float4(uniforms.bounds.xy + half_extent * particle_spawn_offset(draw, emission.shape), impulse);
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
    static_cast<void>(alive ? (alive_indices[base + rank] = id) : id);
}

[[vertex]] auto particle_palette_vertex(const device shader_particle_state* const particles [[buffer(0)]],
    constant float2& target_extent [[buffer(1)]],
    const device uint* const alive_indices [[buffer(2)]],
    const device float4* const palette [[buffer(3)]],
    const device uint2* const ramps [[buffer(4)]],
    constant uint& ramp_count [[buffer(5)]],
    constant float2& stretch_tumble [[buffer(6)]],
    const uint vertex_id [[vertex_id]],
    const uint instance_id [[instance_id]]) -> Particle_vertex_out {
    const uint id = alive_indices[instance_id];
    const shader_particle_state state = particles[id];
    const float2 local = 2.0F * float2(vertex_id & 1U, vertex_id >> 1U) - 1.0F;
    const float life = metal::saturate(state.life);
    const uint2 range = ramps[id % ramp_count];
    const float progress = (1.0F - life) * float(range.y - 1U);
    const uint lower = uint(progress);
    const float4 color = metal::mix(palette[range.x + lower], palette[range.x + metal::min(lower + 1U, range.y - 1U)], metal::fract(progress));
    const float3 random = unit_draws(pcg(uint3(id, state.seed, 0U)));
    const float2 tumbled = particle_tumble_quad(local, (2.0F * random - 1.0F) * stretch_tumble.y * (1.0F - life));
    const float2 velocity = state.position_velocity.zw;
    const float2 stretched = tumbled + velocity * (metal::dot(tumbled, velocity) * metal::fast::rsqrt(metal::length_squared(velocity) + FLT_MIN) * stretch_tumble.x);
    const float2 pixel = state.position_velocity.xy + 2.0F * metal::max(state.size, 1.5F) * stretched;
    const half alpha = half(metal::saturate(life * color.a));
    return {float4((pixel * (2.0F / target_extent) - 1.0F) * float2(1.0F, -1.0F), 0.0F, 1.0F), local, half4(half3(color.rgb) * alpha, alpha)};
}

[[fragment]] auto particle_fragment(const Particle_vertex_out in [[stage_in]]) -> half4 { return in.color * (1.0H - half(metal::smoothstep(0.0F, 1.0F, metal::fast::length(in.local)))); }
