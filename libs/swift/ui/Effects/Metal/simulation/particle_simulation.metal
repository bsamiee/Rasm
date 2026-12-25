#include <metal_stdlib>

#include "graphics/effects/particles.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/optics.h"
#include "simulation/cells.h"
#include "simulation/particle_flow.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool particle_curls [[function_constant(0)]];
constant bool particle_flocks [[function_constant(1)]];
constant bool particle_children [[function_constant(2)]];
constant float particle_nowhere = 1e9F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Particle_birth {
    bool due;
    uint number;
    uint strain;
    float age;
    float2 origin;
    float2 carried;
};

struct Particle_vertex_out {
    float4 position [[position]];
    float2 local;
    half4 color [[flat]];
    float softness [[flat]];
    uint slice [[flat]];
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto particle_draws(const uint slot, const uint number, const uint seed) -> float4 { return unit_draws(int4(as_type<int>(slot), as_type<int>(number), 0, 0), seed); }

static inline auto particle_stage(const uint id, const constant shader_particle_flight* const flights) -> uint {
    static_assert(shader_particle_most_stages == 3);
    return uint(id >= flights[1].first) + uint(id >= flights[2].first) + uint(id >= flights[3].first);
}

static inline auto particle_flow_age(const constant shader_particle_births& births, const uint back) -> float {
    const float since = float(back) * births.interval;
    return births.newest_age + since + (births.off > 0.0F ? births.off * metal::floor((since + births.rest) / births.on + 1e-4F) : 0.0F);
}

static inline auto particle_placement(const float2 draw, const shader_particle_emitter shape) -> float2 {
    const float reach = shape == shader_particle_emitter_ellipse ? metal::fast::sqrt(draw.y) : float(shape == shader_particle_emitter_ring);
    return shape == shader_particle_emitter_box ? 2.0F * draw - 1.0F : reach * bearing(math_tau * draw.x);
}

static inline auto particle_flocking(const float4 motion, const device float4* const neighbors, const device uint* const offsets, const constant shader_particle_flock& flock) -> float2 {
    const int2 cell = int2(cell_at(motion.xy, flock.cell_size, flock.grid));
    const int2 last = int2(flock.grid) - 1;
    const auto pull = [&](const float4 other) {
        const float2 delta = other.xy - motion.xy;
        const float squared = metal::length_squared(delta);
        return squared > 0.0F && squared < flock.radius * flock.radius
                   ? float4(flock.alignment * (other.zw - motion.zw) + (flock.cohesion - flock.separation / metal::max(squared, flock.softening)) * delta, 1.0F, 0.0F)
                   : float4(0.0F);
    };
    const auto row = [&](const int step) __attribute__((always_inline)) {
        const int line = cell.y + step;
        const int2 low = metal::clamp(int2(cell.x - 1, line), int2(0), last);
        const uint base = uint(low.y) * flock.grid.x;
        const uint first = offsets[base + uint(low.x)];
        const uint end = line == low.y ? offsets[base + uint(metal::min(cell.x + 1, last.x)) + 1U] : first;
        const uint held = end - first;
        const uint taken = metal::min(held, uint(shader_particle_most_neighbors));
        return fold(0U, taken, 1U, float4(0.0F), [&](const uint index, const float4 sum) { return sum + pull(neighbors[first + uint(ulong(index) * held / taken)]); });
    };
    const float4 total = row(-1) + row(0) + row(1);
    return total.xy / metal::max(total.z, 1.0F);
}

static inline auto particle_tumble_quad(const float2 local, const float3 angles) -> float2 {
    const float3 c = metal::fast::cos(angles);
    const float3 s = metal::fast::sin(angles);
    return rotation(float2(c.z, s.z)) * float2(c.x * local.x, c.y * local.y + s.x * s.y * local.x);
}

static inline auto particle_coverage(const float distance, const float softness) -> half {
    const float feather = metal::max(softness, metal::fwidth(distance));
    return half(1.0F - metal::smoothstep(1.0F - feather, 1.0F, distance));
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void particle_points(const device shader_particle_state* const particles [[buffer(0)]], device float2* const points [[buffer(1)]], const uint index [[thread_position_in_grid]]) {
    const shader_particle_state state = particles[index];
    points[index] = state.life > 0.0F ? state.position_velocity.xy : float2(particle_nowhere);
}

[[kernel]] void particle_neighbors(const device shader_particle_state* const particles [[buffer(0)]],
    const device uint* const ordered [[buffer(1)]],
    device float4* const neighbors [[buffer(2)]],
    const uint index [[thread_position_in_grid]]) {
    const shader_particle_state state = particles[ordered[index]];
    neighbors[index] = state.life > 0.0F ? state.position_velocity : float4(particle_nowhere);
}

[[kernel]] void particle_step(device shader_particle_state* const particles [[buffer(0)]],
    const constant shader_particle_system& system [[buffer(1)]],
    const constant shader_particle_flight* const flights [[buffer(2)]],
    const constant float* const burst_ages [[buffer(3)]],
    const constant shader_particle_flock& flock [[buffer(4), function_constant(particle_flocks)]],
    const device float4* const neighbors [[buffer(5), function_constant(particle_flocks)]],
    const device uint* const offsets [[buffer(6), function_constant(particle_flocks)]],
    const uint index [[thread_position_in_grid]]) {
    const uint id = particle_children ? system.primaries + index : index;
    const uint stage = particle_children ? particle_stage(id, flights) : 0U;
    const constant shader_particle_flight& flight = flights[stage];
    const shader_particle_state state = particles[id];
    const float dt = system.delta_time;

    const auto primary = [&] {
        const constant shader_particle_births& births = system.births;
        const uint back = ((births.count - 1U) % system.primaries + system.primaries - id) % system.primaries;
        const uint number = births.count - 1U - back;
        const bool due = back < births.count && number != state.number;
        const float2 draw = unit_draws(pcg(uint3(number, branch(system.seed, 1U), 0U))).xy;
        const float2 origin = system.emitter.xy + system.emitter.zw * particle_placement(draw, system.shape);
        const float age = !due ? 0.0F : births.per_burst != 0U ? burst_ages[back / births.per_burst] : particle_flow_age(births, back);
        return Particle_birth{due, number, pcg(uint3(number, system.seed, 2U)).x, age, origin, float2(0.0F)};
    };
    const auto child = [&] {
        const uint slot = id - flight.first;
        const shader_particle_state parent = particles[slot % system.primaries];
        const float span = metal::mix(flights[0].lifetime.x, flights[0].lifetime.y, particle_draws(0U, parent.number, system.seed).x);
        const float lived = (1.0F - parent.life) * span;
        const float at = flight.occasion == shader_particle_occasion_death ? span : float(slot / system.primaries + 1U) * flights[0].lifetime.y / float(flight.slots);
        const bool due = parent.number != UINT_MAX && parent.life > -particle_nowhere && at <= span && lived >= at && parent.number != state.number;
        const float2 origin = parent.position_velocity.xy - parent.position_velocity.zw * (metal::min(lived, span) - at);
        const uint strain = flight.first_ramp == flights[0].first_ramp ? parent.strain : pcg(uint3(id, parent.number, system.seed)).x;
        return Particle_birth{due, parent.number, strain, lived - at, origin, parent.position_velocity.zw};
    };
    const auto emit = [&](const Particle_birth birth) {
        const float4 draw = particle_draws(particle_children ? id : 0U, birth.number, system.seed);
        const float span = metal::mix(flight.lifetime.x, flight.lifetime.y, draw.x);
        const float age = metal::min(birth.age, span);
        const float2 impulse = bearing(flight.heading + flight.spread * (draw.y - 0.5F)) * metal::mix(flight.speed.x, flight.speed.y, draw.z) + birth.carried;
        const float held = metal::exp(-flight.drag * age);
        const bool dragged = flight.drag * age > 1e-3F;
        const float reach = dragged ? (1.0F - held) / flight.drag : age;
        const float fall = dragged ? (age - reach) / flight.drag : 0.5F * age * age;
        const float4 motion(birth.origin + impulse * reach + flight.gravity * fall, impulse * held + flight.gravity * reach);
        return shader_particle_state{motion, 1.0F - birth.age / span, metal::mix(flight.radius.x, flight.radius.y, draw.w), birth.number, birth.strain};
    };
    const auto advance = [&] {
        const float4 before = state.position_velocity;
        const float span = metal::mix(flight.lifetime.x, flight.lifetime.y, particle_draws(particle_children ? id : 0U, state.number, system.seed).x);
        const float step = metal::min(dt, state.life * span);
        const float2 radial = before.xy - system.center;
        const float2 curl = is_function_constant_defined(particle_curls) && particle_curls ? system.curl_strength * particle_curl(before.xy, system.curl_scale, system.seed) : float2(0.0F);
        const float2 company = is_function_constant_defined(particle_flocks) && particle_flocks ? particle_flocking(before, neighbors, offsets, flock) : float2(0.0F);
        const float2 drawn = system.swirl * float2(-radial.y, radial.x) - radial * (system.pull / (metal::length_squared(radial) + system.core * system.core));
        const float2 velocity = (before.zw + (flight.gravity + curl + company + drawn) * step) * metal::exp(-flight.drag * step);
        return shader_particle_state{float4(before.xy + 0.5F * (before.zw + velocity) * step, velocity), state.life - dt / span, state.size, state.number, state.strain};
    };

    const Particle_birth birth = particle_children ? child() : primary();
    const shader_particle_state next = birth.due ? emit(birth) : state.life > 0.0F && dt > 0.0F ? advance() : state;
    const float4 motion = next.position_velocity;
    const float size = next.size * metal::max(1.0F, flight.growth);
    const bool2 upper = motion.xy > system.bounds;
    const bool2 lower = motion.xy < 0.0F;
    const bool2 outward = (upper & (motion.zw >= 0.0F)) | (lower & (motion.zw <= 0.0F));
    const float2 reflection = metal::select(system.reflection.xz, system.reflection.yw, upper);
    const bool2 bounced = outward & (reflection >= 0.0F);
    const bool2 outside = (motion.xy < -size) | (motion.xy > system.bounds + size);
    const bool lost = next.life > 0.0F && metal::any(outward & outside & !bounced);
    const float2 wall = metal::select(float2(0.0F), system.bounds, upper);
    const float2 elastic = metal::clamp(metal::fma(wall - motion.xy, reflection, wall), 0.0F, system.bounds);
    const float4 reflected = metal::select(motion, float4(elastic, -motion.zw * reflection), bounced.xyxy);
    particles[id] = shader_particle_state{reflected, lost ? -2.0F * particle_nowhere : next.life, next.size, next.number, next.strain};
}

[[vertex]] auto particle_vertex(const device shader_particle_state* const particles [[buffer(0)]],
    const constant shader_particle_flight* const flights [[buffer(1)]],
    const constant float2& target_extent [[buffer(2)]],
    const constant float4* const palette [[buffer(3)]],
    const constant uint2* const ramps [[buffer(4)]],
    const constant uint& slices [[buffer(5)]],
    const uint vertex_id [[vertex_id]],
    const uint id [[instance_id]]) -> Particle_vertex_out {
    const shader_particle_state state = particles[id];
    const constant shader_particle_flight& flight = flights[particle_stage(id, flights)];
    const float side = metal::min(target_extent.x, target_extent.y);
    const float2 local = 2.0F * float2(vertex_id & 1U, vertex_id >> 1U) - 1.0F;
    const float life = metal::saturate(state.life);
    const uint2 range = ramps[flight.first_ramp + state.strain % flight.ramps];
    const float progress = (1.0F - life) * float(range.y - 1U);
    const uint lower = uint(progress);
    const float4 color = metal::mix(palette[range.x + lower], palette[range.x + metal::min(lower + 1U, range.y - 1U)], metal::fract(progress));
    const uint3 words = pcg(uint3(id, state.number, 0U));
    const float2 tumbled = particle_tumble_quad(local * float2(1.0F, flight.aspect), (2.0F * unit_draws(words) - 1.0F) * flight.tumble * (1.0F - life));
    const float2 velocity = state.position_velocity.zw * side;
    const float speed = metal::fast::length(velocity);
    const float2 direction = speed > 0.0F ? velocity / speed : float2(1.0F, 0.0F);
    const float2 quad = flight.faces_motion != 0U ? float2(-direction.y, direction.x) * tumbled.x - direction * tumbled.y : tumbled;
    const float tail = 0.5F * flight.stretch * speed;
    const float size = state.size * side * metal::mix(flight.growth, 1.0F, life);
    const float radius = metal::max(size, 0.5F);
    const float2 pixel = state.position_velocity.xy * side + radius * quad + direction * (tail * metal::dot(quad, direction));
    const float area = (size / radius) * metal::fast::sqrt(radius / (radius + tail));
    const float fade = flight.fade_start < 1.0F ? metal::saturate(life / (1.0F - flight.fade_start)) : 1.0F;
    const half alpha = half(metal::saturate(fade * color.a * flight.opacity * area));
    const float2 place = state.life > 0.0F ? (pixel * (2.0F / target_extent) - 1.0F) * float2(1.0F, -1.0F) : float2(-2.0F);
    return {float4(place, 0.0F, 1.0F), local, half4(half3(color.rgb) * alpha, alpha), flight.softness, words.x % slices};
}

[[fragment]] auto particle_disc(const Particle_vertex_out in [[stage_in]]) -> half4 { return in.color * particle_coverage(metal::fast::length(in.local), in.softness); }

[[fragment]] auto particle_paper(const Particle_vertex_out in [[stage_in]]) -> half4 {
    return in.color * particle_coverage(metal::max(metal::abs(in.local.x), metal::abs(in.local.y)), in.softness);
}

[[fragment]] auto particle_picture(const Particle_vertex_out in [[stage_in]], const metal::texture2d_array<half> pictures [[texture(0)]], const constant uint& tinted [[buffer(0)]]) -> half4 {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_zero, metal::filter::linear, metal::mip_filter::linear);
    const half4 sprite = pictures.sample(smooth, in.local * 0.5F + 0.5F, in.slice);
    return sprite * (tinted != 0U ? in.color : half4(in.color.a));
}
