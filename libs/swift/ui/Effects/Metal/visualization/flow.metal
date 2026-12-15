#include <metal_stdlib>

#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "simulation/particle_flow.h"
#include "visualization/visualization.h"

#pragma METAL fp math_mode(relaxed)

// --- [MODELS] --------------------------------------------------------------------------

struct Trail_vertex {
    float4 position [[position]];
    float4 color [[flat]];
    float2 local;
    float half_length [[flat]];
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto flow_seed(const uint particle, const uint salt, const uint seed, const float2 lifetime) -> float4 {
    const float4 random = unit_draws(int4(as_type<int>(particle), as_type<int>(salt), 0, 0), seed);
    const float life = metal::mix(lifetime.x, lifetime.y, random.w);
    return float4(random.xy, random.z * life, life);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] auto flow_trails_seed(
    device float4* const particles [[buffer(0)]], const constant uint& seed [[buffer(1)]], const constant float2& lifetime [[buffer(2)]], const uint index [[thread_position_in_grid]]) -> void {
    particles[index] = flow_seed(index, 0U, seed, lifetime);
}

[[kernel]] auto flow_trails_step(const device float4* const previous [[buffer(0)]],
    device float4* const next [[buffer(1)]],
    const constant float4& step [[buffer(2)]],
    const constant uint2& random [[buffer(3)]],
    const metal::texture2d<float> vectors [[texture(0)]],
    const uint index [[thread_position_in_grid]]) -> void {
    const float4 state = previous[index];
    const auto velocity = [&](const float2 at) {
        const float2 sample = particle_flow_sample(vectors, at).xy;
        return metal::select(float2(0.0F), sample, metal::isfinite(sample));
    };
    const float2 position = particle_flow_step(state.xy, step.x, velocity);
    const float age = state.z + step.y;
    const bool alive = age < state.w && metal::all(position >= 0.0F) && metal::all(position <= 1.0F);
    const auto respawn = [&]() {
        const float4 replacement = flow_seed(index, random.y, random.x, step.zw);
        return float4(replacement.xy, -step.y, replacement.w);
    };
    next[index] = alive ? float4(position, age, state.w) : respawn();
}

[[vertex]] auto flow_trails_screen(const uint index [[vertex_id]]) -> Visualization_vertex {
    const float2 cell = strip_corner(index);
    return {visualization_clip(cell, float2(1.0F)), cell, 0U};
}

[[fragment]] auto flow_trails_fade(
    const Visualization_vertex input [[stage_in]], const metal::texture2d<float, metal::access::read> history [[texture(0)]], const constant float& retention [[buffer(0)]]) -> float4 {
    const float4 old = retention > 0.0F ? history.read(uint2(input.position.xy)) : float4(0.0F);
    const float4 faded = old * retention;
    const bool4 stranded = half4(faded) == half4(old);
    const float4 decrement = metal::max(float4(0x1p-24F), metal::abs(old) * 0x1p-11F);
    const float4 decayed = metal::select(faded, metal::copysign(metal::max(float4(0.0F), metal::abs(old) - decrement), old), stranded & bool4(retention < 1.0F));
    return metal::select(decayed, float4(0.0F), metal::abs(decayed) < 3.1e-5F);
}

[[vertex]] auto flow_trails_vertex(const device float4* const previous [[buffer(0)]],
    const device float4* const current [[buffer(1)]],
    const constant float4& viewport [[buffer(2)]],
    const constant float4* const colors [[buffer(3)]],
    const constant uint& count [[buffer(4)]],
    const uint corner [[vertex_id]],
    const uint index [[instance_id]]) -> Trail_vertex {
    const float4 prior = previous[index];
    const float4 next = current[index];
    const float2 from = prior.xy * viewport.xy;
    const float2 end = next.xy * viewport.xy;
    const float travel = metal::length(end - from);
    const float2 along = travel > 0.0F ? (end - from) / travel : float2(1.0F, 0.0F);
    const float2 side = strip_corner(corner) * 2.0F - 1.0F;
    const float reach = viewport.z + 1.0F;
    const float2 local = float2(side.x * (0.5F * travel + reach), side.y * reach);
    const float2 at = 0.5F * (from + end) + along * local.x + float2(-along.y, along.x) * local.y;
    const float opacity = next.z < 0.0F ? 0.0F : metal::saturate(1.0F - next.z / next.w);
    return {
        opacity > 0.0F ? visualization_clip(at, viewport.xy) : float4(2.0F, 2.0F, 0.0F, 1.0F),
        premultiply(visualization_ramp(colors, count, travel / metal::max(viewport.w, FLT_MIN))) * opacity,
        local,
        0.5F * travel
    };
}

[[fragment]] auto flow_trails_fragment(const Trail_vertex input [[stage_in]], const constant float4& viewport [[buffer(0)]]) -> float4 {
    const float2 offset = float2(metal::max(metal::abs(input.local.x) - input.half_length, 0.0F), input.local.y);
    return input.color * sdf_aa_fill(metal::fast::length(offset) - viewport.z, 1.0F);
}
