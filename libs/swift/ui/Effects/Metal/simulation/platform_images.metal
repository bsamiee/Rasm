#include <metal_stdlib>

#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/shading/accumulation.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/sequences.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto depth_at(const metal::texture2d<float, metal::access::read> depth, const uint2 p) -> float { return depth.read(p).r; }

static inline auto depth_at(const metal::depth2d<float, metal::access::read> depth, const uint2 p) -> float { return depth.read(p); }

static inline auto previous_world(const float4 current, const uint id, const device metal::float4x4* const transforms, const uint count) -> float4 {
    return id < count ? transforms[id] * current : current;
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_KERNEL("pyramid_mean", image_levels, pyramids::Mean);
INSTANTIATE_KERNEL("pyramid_minimum", image_levels, pyramids::Minimum);
INSTANTIATE_KERNEL("pyramid_maximum", image_levels, pyramids::Maximum);
INSTANTIATE_KERNEL("native_pyramid_mean", image_levels, pyramids::Mean, metal::depth2d<float, metal::access::read>);
INSTANTIATE_KERNEL("native_pyramid_minimum", image_levels, pyramids::Minimum, metal::depth2d<float, metal::access::read>);
INSTANTIATE_KERNEL("native_pyramid_maximum", image_levels, pyramids::Maximum, metal::depth2d<float, metal::access::read>);

template <typename Depth>
[[kernel]] void frame_reprojection(metal::texture2d<float, metal::access::write> motion [[texture(0)]],
    metal::texture2d<float, metal::access::write> reactive [[texture(1)]],
    Depth depth [[texture(2)]],
    metal::texture2d<uint, metal::access::read> object_ids [[texture(3)]],
    constant metal::float4x4& inverse_view_projection [[buffer(0)]],
    constant metal::float4x4& previous_view_projection [[buffer(1)]],
    const device metal::float4x4* const previous_from_current [[buffer(2)]],
    const device float* const reactivity [[buffer(3)]],
    constant uint& objects [[buffer(4)]],
    constant float2& current_jitter [[buffer(5)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const float2 extent(motion.get_width(), motion.get_height());
    const float2 center = float2(gid) + 0.5F - current_jitter;
    const float2 projected = (center / extent - 0.5F) * float2(2.0F, -2.0F);
    const float4 current = inverse_view_projection * float4(projected, depth_at(depth, gid), 1.0F);
    const uint id = object_ids.read(gid).r;
    const float4 previous = previous_view_projection * previous_world(current, id, previous_from_current, objects);
    const bool valid = previous.w > 0.0F && previous.z >= 0.0F && previous.z <= previous.w && metal::all(metal::isfinite(previous));
    const float2 reprojected = valid ? (previous.xy / previous.w * float2(0.5F, -0.5F) + 0.5F) * extent : center;
    const float alert = valid && metal::all(reprojected >= 0.0F) && metal::all(reprojected < extent) ? (id < objects ? reactivity[id] : 0.0F) : 1.0F;
    motion.write(float4(reprojected - center, 0.0F, 0.0F), gid);
    reactive.write(float4(metal::saturate(alert)), gid);
}

INSTANTIATE_KERNEL("frame_inputs", frame_reprojection, metal::texture2d<float, metal::access::read>);
INSTANTIATE_KERNEL("frame_inputs_depth", frame_reprojection, metal::depth2d<float, metal::access::read>);

[[kernel]] void bounce_light(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> lighting [[texture(1)]],
    metal::texture2d<float, metal::access::read> positions [[texture(2)]],
    metal::texture2d<float, metal::access::read> normals [[texture(3)]],
    constant float2& radius [[buffer(0)]],
    constant uint& frame [[buffer(1)]],
    const uint2 gid [[thread_position_in_grid]]) {
    constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
    const float4 center = positions.read(gid);
    const float3 normal = safe_normalize(normals.read(gid).xyz);
    const float2 draw = sample_sequence(gid, frame, 0U)(0U).square;
    const auto sector = [&](const auto slice) {
        const float2 direction = bearing(math_tau * (float(slice) + draw.x) / 4.0F) * radius.x;
        const auto at = [&](const float layer) { return int2(metal::round(direction * ((layer + draw.y) / 3.0F))); };
        const auto gather = [&](const int2 offset) {
            const int2 sample_at = int2(gid) + offset;
            const float4 other = positions.read(edge, sample_at);
            const auto transport = [&]() {
                const float3 delta = other.xyz - center.xyz;
                const float distance = metal::fast::length(delta);
                const float3 arrival = delta / metal::max(distance, FLT_MIN);
                const float3 emitter = safe_normalize(normals.read(edge, sample_at).xyz);
                const float facing = metal::saturate(metal::dot(normal, arrival));
                const float emitter_facing = metal::saturate(-metal::dot(emitter, arrival));
                const float falloff = metal::saturate(1.0F - distance / radius.y);
                return float4(lighting.read(edge, sample_at).rgb * facing * emitter_facing * falloff * falloff, facing * falloff);
            };
            return other.w > 0.0F && metal::all(metal::isfinite(other.xyz)) ? transport() : float4(0.0F);
        };
        const float4 near = gather(at(0.5F));
        const float4 mid = gather(at(1.5F));
        const float4 far = gather(at(2.5F));
        return near.rgb + mid.rgb * (1.0F - near.a) + far.rgb * (1.0F - metal::max(near.a, mid.a));
    };
    output.write(center.w > 0.0F && metal::all(metal::isfinite(center.xyz)) ? float4((sector(0U) + sector(1U) + sector(2U) + sector(3U)) / 12.0F, center.w) : float4(float3(0.0F), center.w), gid);
}

[[kernel]] void bounce_light_resolve(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> resolved [[texture(1)]],
    metal::texture2d<float, metal::access::write> resolved_state [[texture(2)]],
    metal::texture2d<float, metal::access::read> incoming [[texture(3)]],
    metal::texture2d<float, metal::access::read> motion [[texture(4)]],
    metal::texture2d<float, metal::access::read> position [[texture(5)]],
    metal::texture2d<float, metal::access::sample> history [[texture(6)]],
    metal::texture2d<float, metal::access::sample> state [[texture(7)]],
    metal::texture2d<float, metal::access::read> previous_position [[texture(8)]],
    metal::texture2d<uint, metal::access::read> object_ids [[texture(9)]],
    constant metal_accumulation& settings [[buffer(0)]],
    const device metal::float4x4* const previous_from_current [[buffer(1)]],
    constant uint& objects [[buffer(2)]],
    constant float& tolerance [[buffer(3)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const float4 world = position.read(gid);
    const float4 expected = previous_world(float4(world.xyz, 1.0F), objects > 0U ? object_ids.read(gid).r : objects, previous_from_current, objects);
    constexpr metal::sampler border(metal::coord::pixel, metal::address::clamp_to_zero);
    const auto agreement = [&](const int2 at) {
        const float4 stored = previous_position.read(border, at);
        const float away = metal::fast::distance(expected.xyz / expected.w, stored.xyz);
        return world.w > 0.0F && stored.w > 0.0F && metal::isfinite(away) ? 1.0F - metal::smoothstep(0.5F * tolerance, tolerance, away) : 0.0F;
    };
    const shading::History held = shading::accumulated(settings, incoming, history, state, gid, shading::sample_position(gid) + motion.read(gid).xy, agreement);
    const float4 result(held.mean.rgb, incoming.read(gid).a);
    resolved.write(result, gid);
    resolved_state.write(held.state(), gid);
    output.write(result, gid);
}
