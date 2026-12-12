#include <metal_stdlib>

#include "graphics/shading/color.h"
#include "graphics/shading/primitives.h"
#include "particle_flow.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Layer_particle {
    float4 position [[position]];
    float2 local;
    half4 color;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto particle_quad(const uint index) -> float2 { return float2(index & 1U, index >> 1U) * 2.0F - 1.0F; }

static inline auto particle_coordinate(const float2 p, const float2 extent) -> float4 { return float4((p / extent - 0.5F) * float2(2.0F, -2.0F), 0.0F, 1.0F); }

static inline auto particle_image_sample(const metal::texture2d<float> image, const float2 uv, const float2 spacing) -> float4 {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const auto tap = [&](const float2 corner) { return image.sample(linear, uv + spacing * corner); };
    return 0.25F * (tap(float2(-1.0F, -1.0F)) + tap(float2(1.0F, -1.0F)) + tap(float2(-1.0F, 1.0F)) + tap(float2(1.0F, 1.0F)));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void image_particles(const metal::texture2d<float> source [[texture(0)]],
    const metal::texture2d<float> destination [[texture(1)]],
    device float4* const geometry [[buffer(0)]],
    device float4* const ink [[buffer(1)]],
    constant uint2& lattice [[buffer(2)]],
    constant float4& source_bounds [[buffer(3)]],
    constant float4& target_bounds [[buffer(4)]],
    constant float4& motion [[buffer(5)]],
    constant uint& seed [[buffer(6)]],
    const uint index [[thread_position_in_grid]]) {
    const float2 uv = (float2(index % lattice.x, index / lattice.x) + 0.5F) / float2(lattice);
    const float2 area = 0.25F / float2(lattice);
    const float progress = motion.x;
    const float movement = metal::sinpi(progress);
    const float2 displacement = particle_curl(uv, 0.12F, seed) * (motion.y * movement);
    const float4 bounds = metal::mix(source_bounds, target_bounds, metal::smoothstep(0.0F, 1.0F, progress));
    const float4 first = particle_image_sample(source, uv, area);
    const float4 second = particle_image_sample(destination, uv, area);
    const float radius = motion.z * metal::mix(0.7F, 1.0F, movement);
    geometry[index] = float4(bounds.xy + uv * bounds.zw + displacement, radius, 0.0F);
    ink[index] = metal::mix(first, second, progress);
}

[[vertex]] auto image_particles_vertex(const device float4* const geometry [[buffer(0)]],
    const device float4* const ink [[buffer(1)]],
    constant float2& extent [[buffer(2)]],
    const uint vertex_id [[vertex_id]],
    const uint index [[instance_id]]) -> Layer_particle {
    const float2 local = particle_quad(vertex_id);
    const float4 point = geometry[index];
    return Layer_particle{particle_coordinate(point.xy + local * point.z, extent), local, half4(ink[index])};
}

[[fragment]] auto image_particles_ink(const Layer_particle in [[stage_in]]) -> half4 {
    const float distance = metal::length(in.local);
    return in.color * half(1.0F - metal::smoothstep(0.72F, 1.0F, distance));
}

[[vertex]] auto celebration_burst(constant float4& layout [[buffer(0)]],
    constant float4& launch [[buffer(1)]],
    constant float4& physics [[buffer(2)]],
    const device float4* const colors [[buffer(3)]],
    constant uint& color_count [[buffer(4)]],
    constant uint& seed [[buffer(5)]],
    const uint vertex_id [[vertex_id]],
    const uint index [[instance_id]]) -> Layer_particle {
    const float4 random = unit_draws(int4(int(index), 0, 0, 0), seed);
    const float time = physics.x;
    const float age = metal::saturate(time / physics.y);
    const float2 origin = layout.xy * layout.zw;
    const float2 sign = float2(1.0F, -1.0F);
    const float2 velocity = bearing(-M_PI_2_F + (random.x - 0.5F) * launch.w) * (launch.z * metal::mix(0.4F, 1.0F, random.y));
    const float drag = launch.x;
    const float decay = drag > 0.0F ? (1.0F - metal::exp(-drag * time)) / drag : time;
    const float gravity = drag > 0.0F ? physics.z * (time - decay) / drag : 0.5F * physics.z * time * time;
    const float facing = metal::cospi(random.y + (3.0F + 5.0F * random.z) * time);
    const float rotation_angle = math_tau * (random.z + random.w * time);
    const float2 local = particle_quad(vertex_id);
    const float2 size = float2(0.65F * metal::max(metal::abs(facing), 0.08F), 1.0F) * (launch.y * (0.65F + 0.7F * random.w));
    const float2 travel = velocity * decay + float2(0.0F, gravity) + float2(metal::sinpi(time * 9.0F + random.x) * 5.0F * age, 0.0F);
    const bool reduced = physics.w != 0.0F;
    const float2 center = reduced ? origin : origin + travel;
    const float2 displacement = reduced ? local * launch.y * 2.0F : rotation(rotation_angle) * (local * size);
    const float4 ink = colors[index % color_count];
    const float brightness = reduced ? 1.0F : metal::mix(0.6F, 1.0F, metal::abs(facing));
    const float alpha = 1.0F - metal::smoothstep(reduced ? 0.0F : 0.64F, 1.0F, age);
    return Layer_particle{particle_coordinate(center + displacement, layout.zw), reduced ? local : local * sign, half4(premultiply(ink * float4(float3(brightness), 1.0F), alpha))};
}

[[fragment]] auto celebration_paper(const Layer_particle in [[stage_in]]) -> half4 {
    const float edge = metal::max(metal::abs(in.local.x), metal::abs(in.local.y));
    return in.color * half(1.0F - metal::smoothstep(0.88F, 1.0F, edge));
}

[[kernel]] void curl_ribbons_seed(device float2* const positions [[buffer(0)]],
    const device uint& head [[buffer(1)]],
    constant uint& length [[buffer(2)]],
    constant float2& extent [[buffer(3)]],
    constant uint& seed [[buffer(4)]],
    const uint index [[thread_position_in_grid]]) {
    if (head == 0U) {
        positions[index] = unit_draws(pcg(uint3(index / length, seed, 0U))).xy * extent;
    }
}

[[kernel]] void curl_ribbons_step(device float2* const positions [[buffer(0)]],
    const device uint& head [[buffer(1)]],
    constant uint& length [[buffer(2)]],
    constant float2& extent [[buffer(3)]],
    constant uint& seed [[buffer(4)]],
    constant float2& step [[buffer(5)]],
    const uint index [[thread_position_in_grid]]) {
    const uint start = index * length;
    const float2 previous = positions[start + head % length];
    const float2 velocity = particle_curl(previous, step.x, seed);
    const float2 next = previous + step.y * velocity;
    const bool inside = metal::all(next >= 0.0F) && metal::all(next < extent);
    positions[start + (head + 1U) % length] = inside ? next : unit_draws(pcg(uint3(index, seed, head))).xy * extent;
}

[[kernel]] void curl_ribbons_advance(device uint& head [[buffer(0)]], constant uint& length [[buffer(1)]], const uint index [[thread_position_in_grid]]) {
    head = head == ~0U ? length : head + index + 1U;
}

[[vertex]] auto curl_ribbons(const device float2* const positions [[buffer(0)]],
    const device uint& head [[buffer(1)]],
    constant uint& length [[buffer(2)]],
    constant float4& layout [[buffer(3)]],
    constant float4& root [[buffer(4)]],
    constant float4& tip [[buffer(5)]],
    const uint vertex_id [[vertex_id]],
    const uint index [[instance_id]]) -> Layer_particle {
    const uint age = vertex_id / 2U;
    const uint newest = head % length;
    const auto point = [&](const uint i) { return positions[index * length + (newest + length - i) % length]; };
    const float2 p = point(age);
    const float2 before = point(metal::max(age, 1U) - 1U);
    const float2 after = point(metal::min(age + 1U, length - 1U));
    const float2 tangent = before - after;
    const float shade = (1.0F - float(age) / float(length - 1U)) * float(metal::length(tangent) < layout.w);
    const float side = vertex_id % 2U == 0U ? -1.0F : 1.0F;
    const float2 across = safe_normalize(tangent.yx * float2(-1.0F, 1.0F)) * (layout.z * shade) * side;
    const float4 color = premultiply(metal::mix(tip, root, shade), shade * shade);
    return Layer_particle{particle_coordinate(p + across, layout.xy), float2(side, shade), half4(color)};
}

[[fragment]] auto curl_ribbons_ink(const Layer_particle in [[stage_in]]) -> half4 { return in.color * half(1.0F - metal::smoothstep(0.65F, 1.0F, metal::abs(in.local.x))); }
