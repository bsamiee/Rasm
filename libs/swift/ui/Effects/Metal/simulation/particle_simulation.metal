#include <metal_stdlib>

#include "graphics/effects/particles.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/optics.h"
#include "simulation/cells.h"
#include "simulation/particle_flow.h"

#pragma METAL fp math_mode(relaxed)

// --- [TYPES] ---------------------------------------------------------------------------

enum class Particle_emitter : uint { box, ellipse, ring, point };

// --- [CONSTANTS] -----------------------------------------------------------------------

constant bool particle_curls [[function_constant(0)]];
constant bool particle_flocks [[function_constant(1)]];
constant bool particle_subemits [[function_constant(2)]];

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

struct Particle_vertex_out {
    float4 position [[position]];
    float2 local;
    half4 color [[flat]];
    float softness [[flat]];
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto particle_life(const shader_particle_state state, const shader_particle_uniforms uniforms, const float draw) -> float {
    return state.life - uniforms.delta_time / metal::mix(uniforms.launch.x, uniforms.launch.y, draw);
}

static inline auto particle_spawn_offset(const float2 draw, const Particle_emitter shape) -> float2 {
    const float reach = shape == Particle_emitter::ellipse ? metal::fast::sqrt(draw.y) : float(shape == Particle_emitter::ring);
    return shape == Particle_emitter::box ? 2.0F * draw.xy - 1.0F : reach * float2(metal::fast::cospi(2.0F * draw.x), metal::fast::sinpi(2.0F * draw.x));
}

static inline auto particle_tumble_quad(const float2 local, const float3 angles) -> float2 {
    const float3 c = metal::fast::cos(angles);
    const float3 s = metal::fast::sin(angles);
    return rotation(float2(c.z, s.z)) * float2(c.x * local.x, c.y * local.y + s.x * s.y * local.x);
}

static inline auto particle_flocking(const float4 motion, const device float4* const neighbors, const device uint* const offsets, const constant shader_particle_flock& flock) -> float2 {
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

[[kernel]] void particle_step(device shader_particle_state* const particles [[buffer(0)]],
    constant shader_particle_uniforms& uniforms [[buffer(1)]],
    device uint* const alive_indices [[buffer(2)]],
    device metal::atomic_uint* const indirect [[buffer(3)]],
    constant Particle_emission& emission [[buffer(4)]],
    constant Particle_forces& forces [[buffer(5)]],
    const device shader_particle_state* const previous [[buffer(6), function_constant(particle_subemits)]],
    constant shader_particle_flock& flock [[buffer(7), function_constant(particle_flocks)]],
    const device float4* const neighbors [[buffer(8), function_constant(particle_flocks)]],
    const device uint* const offsets [[buffer(9), function_constant(particle_flocks)]],
    const uint id [[thread_position_in_grid]],
    const uint count [[threads_per_grid]]) {
    const shader_particle_state state = particles[id];
    const float dt = uniforms.delta_time;
    const auto draw_at = [&](const uint index, const uint seed) { return unit_draws(int4(as_type<int>(index), as_type<int>(seed), 0, 0), uniforms.seed); };
    const float life = particle_life(state, uniforms, draw_at(id, state.seed).x);
    const uint primary_count = (count - 1U) / (1U + metal::min(emission.children, count - 1U)) + 1U;
    const bool child = is_function_constant_defined(particle_subemits) && particle_subemits && id >= primary_count;
    const bool expired = state.active == 0U || life <= 0.0F;
    const uint parent_id = child ? (id - primary_count) % primary_count : id;
    const auto subemit = [&] {
        const shader_particle_state parent = previous[parent_id];
        return parent.active != 0U && particle_life(parent, uniforms, draw_at(parent_id, parent.seed).x) <= 0.0F;
    };
    const auto admitted = [&] {
        return uniforms.birth_probability >= 1.0F || (uniforms.birth_probability > 0.0F && unit_draws(pcg(uint3(id, uniforms.frame_seed, uniforms.seed))).x < uniforms.birth_probability);
    };
    const bool spawned = expired && dt > 0.0F && (child ? subemit() : admitted());
    const uint seed = state.seed + uint(spawned);
    const float4 draw = spawned ? draw_at(id, seed) : float4(0.0F);
    const float size = spawned ? metal::mix(uniforms.radius.x, uniforms.radius.y, draw.w) : state.size;
    const auto advect = [&] {
        const float2 p = state.position_velocity.xy;
        const float2 radial = p - uniforms.bounds.xy;
        const float2 curl = is_function_constant_defined(particle_curls) && particle_curls ? forces.curl_strength * particle_curl(p, forces.curl_scale, uniforms.seed) : float2(0.0F);
        const float2 company = is_function_constant_defined(particle_flocks) && particle_flocks ? particle_flocking(state.position_velocity, neighbors, offsets, flock) : float2(0.0F);
        const float2 force = uniforms.gravity + curl + forces.vortex * float2(-radial.y, radial.x) + company;
        const float2 velocity = (state.position_velocity.zw + force * dt) * uniforms.damping;
        return float4(p + 0.5F * (state.position_velocity.zw + velocity) * dt, velocity);
    };
    const auto emit = [&] {
        const float2 impulse = bearing(uniforms.direction.x + uniforms.direction.y * (draw.y - 0.5F)) * metal::mix(uniforms.launch.z, uniforms.launch.w, draw.z);
        const float2 origin = uniforms.emitter.xy + uniforms.emitter.zw * particle_spawn_offset(draw.zw, emission.shape);
        return child ? previous[parent_id].position_velocity + float4(0.0F, 0.0F, impulse) : float4(origin, impulse);
    };
    const float4 motion = spawned ? emit() : expired || dt == 0.0F ? state.position_velocity : advect();
    const bool2 upper = motion.xy > uniforms.bounds.zw;
    const bool2 lower = motion.xy < 0.0F;
    const bool2 outward = (upper & (motion.zw >= 0.0F)) | (lower & (motion.zw <= 0.0F));
    const float2 reflection = metal::select(uniforms.reflection.xz, uniforms.reflection.yw, upper);
    const bool2 bounced = outward & (reflection >= 0.0F);
    const bool2 outside = (motion.xy < -size) | (motion.xy > uniforms.bounds.zw + size);
    const bool alive = (spawned || !expired) && !metal::any(outward & outside & !bounced);
    const float4 reflected = float4(metal::clamp(motion.xy, 0.0F, uniforms.bounds.zw), -motion.zw * reflection);
    particles[id] = shader_particle_state{metal::select(motion, reflected, bounced.xyxy), spawned ? 1.0F : metal::max(life, 0.0F), size, uint(alive), seed};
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
    constant float4& style [[buffer(6)]],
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
    const float2 tumbled = particle_tumble_quad(local, (2.0F * random - 1.0F) * style.y * (1.0F - life));
    const float2 velocity = state.position_velocity.zw;
    const float speed = metal::fast::length(velocity);
    const float tail = 0.5F * style.x * speed;
    const float radius = metal::max(state.size, 0.5F);
    const float2 direction = speed > 0.0F ? velocity / speed : float2(1.0F, 0.0F);
    const float2 stretched = radius * tumbled + direction * (tail * metal::dot(tumbled, direction));
    const float2 pixel = state.position_velocity.xy + stretched;
    const float stretch = radius / (radius + tail);
    const float area = (state.size / radius) * metal::fast::sqrt(stretch);
    const half alpha = half(metal::saturate(life * color.a * style.z * area));
    return {float4((pixel * (2.0F / target_extent) - 1.0F) * float2(1.0F, -1.0F), 0.0F, 1.0F), local, half4(half3(color.rgb) * alpha, alpha), style.w};
}

[[fragment]] auto particle_fragment(const Particle_vertex_out in [[stage_in]]) -> half4 {
    const float distance = metal::fast::length(in.local);
    const float feather = metal::max(in.softness, metal::fwidth(distance));
    return in.color * half(1.0F - metal::smoothstep(1.0F - feather, 1.0F, distance));
}
