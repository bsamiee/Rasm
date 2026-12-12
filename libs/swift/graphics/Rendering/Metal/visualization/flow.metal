#include <metal_stdlib>

#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "visualization.h"

using namespace metal;

// --- [MODELS] --------------------------------------------------------------------------

struct Trail_vertex {
    float4 position [[position]];
    float4 segment [[flat]];
    float2 at;
    float2 style [[flat]];
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto flow_seed(const uint particle, const uint salt, const uint seed, const float2 lifetime) -> float4 {
    const float4 random = unit_draws(int4(as_type<int>(particle), as_type<int>(salt), 0, 0), seed);
    const float life = mix(lifetime.x, lifetime.y, random.w);
    return float4(random.xy, random.z * life, life);
}

static inline auto flow_vector(const texture2d<float> vectors, const float2 at) -> float2 {
    constexpr sampler lookup(coord::normalized, address::clamp_to_edge, filter::linear);
    const float2 sample = vectors.sample(lookup, at).xy;
    return select(float2(0.0F), sample, isfinite(sample));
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
    const texture2d<float> vectors [[texture(0)]],
    const uint index [[thread_position_in_grid]]) -> void {
    const float4 state = previous[index];
    const float2 start = flow_vector(vectors, state.xy);
    const float2 middle = state.xy + start * (step.x * 0.5F);
    const auto integrate = [&]() { return state.xy + flow_vector(vectors, middle) * step.x; };
    const float2 position = all(isfinite(middle)) ? integrate() : float2(NAN);
    const float age = state.z + step.y;
    const bool alive = age < state.w && all(position >= 0.0F) && all(position <= 1.0F);
    const auto respawn = [&]() {
        const float4 replacement = flow_seed(index, random.y, random.x, step.zw);
        return float4(replacement.xy, -step.y, replacement.w);
    };
    next[index] = alive ? float4(position, age, state.w) : respawn();
}

[[kernel]] auto flow_trails_fade(const texture2d<float, access::write> output [[texture(0)]],
    const texture2d<float, access::read> previous [[texture(1)]],
    const constant float& retention [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) -> void {
    const float4 old = retention > 0.0F ? previous.read(gid) : float4(0.0F);
    const float4 faded = old * retention;
    const bool4 stranded = half4(faded) == half4(old);
    const float4 decrement = max(float4(0x1p-24F), abs(old) * 0x1p-11F);
    const float4 decayed = select(faded, copysign(max(float4(0.0F), abs(old) - decrement), old), stranded & bool4(retention < 1.0F));
    output.write(select(decayed, float4(0.0F), abs(decayed) < 3.1e-5F), gid);
}

[[vertex]] auto flow_trails_vertex(const device float4* const previous [[buffer(0)]],
    const device float4* const current [[buffer(1)]],
    const constant float4& viewport [[buffer(2)]],
    const uint corner [[vertex_id]],
    const uint index [[instance_id]]) -> Trail_vertex {
    const float4 prior = previous[index];
    const float4 next = current[index];
    const float2 from = (next.z < 0.0F ? next.xy : prior.xy) * viewport.xy;
    const float2 end = next.xy * viewport.xy;
    const float2 radii = float2(viewport.z + 1.0F);
    const float2 lo = min(from, end) - radii;
    const float2 hi = max(from, end) + radii;
    const float2 uv = float2(corner & 1U, corner >> 1U);
    const float2 at = mix(lo, hi, uv);
    const float2 ndc = at / viewport.xy * float2(2.0F, -2.0F) + float2(-1.0F, 1.0F);
    const float2 style = float2(length(end - from) / max(viewport.w, FLT_MIN), next.z < 0.0F ? 0.0F : saturate(1.0F - next.z / next.w));
    return {float4(ndc, 0.0F, 1.0F), float4(from, end), at, style};
}

[[fragment]] auto flow_trails_fragment(
    const Trail_vertex input [[stage_in]], const constant float4& viewport [[buffer(2)]], const constant float4* const colors [[buffer(3)]], const constant uint& count [[buffer(4)]]) -> float4 {
    const float d = field_capsule(input.at, input.segment.xy, input.segment.zw, viewport.z, viewport.z).distance;
    return premultiply(visualization_ramp(colors, count, input.style.x), sdf_aa_fill(d, 1.0F) * input.style.y);
}
