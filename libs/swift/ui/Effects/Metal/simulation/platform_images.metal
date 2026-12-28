#include <metal_stdlib>

#include "graphics/reconstruction/accumulation.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/random/sequences.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto depth_at(const metal::texture2d<float, metal::access::read> depth, const uint2 p) -> float { return depth.read(p).r; }

static inline auto depth_at(const metal::depth2d<float, metal::access::read> depth, const uint2 p) -> float { return depth.read(p); }

static inline auto previous_world(const float4 current, const uint id, const device metal::float4x4* const transforms, const uint count) -> float4 {
    return id < count ? transforms[id] * current : current;
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <typename Depth>
[[kernel]] void frame_reprojection(metal::texture2d<float, metal::access::write> motion [[texture(0)]],
    metal::texture2d<float, metal::access::write> reactive [[texture(1)]],
    Depth depth [[texture(2)]],
    metal::texture2d<uint, metal::access::read> object_ids [[texture(3)]],
    constant metal_depth_view& current [[buffer(0)]],
    constant metal_camera_parameters& previous [[buffer(1)]],
    const device metal::float4x4* const previous_from_current [[buffer(2)]],
    const device float* const reactivity [[buffer(3)]],
    constant uint& objects [[buffer(4)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const metal_camera_parameters camera = current.camera;
    const metal_depth_coding meters = current.depth;
    const float2 steady = shading::sample_position(gid) - float2(current.jitter);
    const float center = meters(depth_at(depth, gid));
    const bool surface = metal::isfinite(center);
    const uint id = object_ids.read(gid).r;
    const auto placed = [&] {
        const float4 world(world_point(camera, steady, surface ? center : 1.0F), 1.0F);
        return camera_pixel(previous, previous_world(world, id, previous_from_current, objects));
    };
    const bool near = surface || camera.lens.kind == metal_projection_code_orthographic;
    const float2 before = (near ? placed() : distant(previous, world_ray(camera, steady).direction)).point;
    const bool valid = present(before);
    const float alert = valid && shading::inside_extent(before, texture_extent(motion)) ? (id < objects ? reactivity[id] : 0.0F) : 1.0F;
    motion.write(float4(valid ? before - steady : float2(0.0F), 0.0F, 0.0F), gid);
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
    metal::texture2d<float, metal::access::write> resolved_distance [[texture(3)]],
    metal::texture2d<float, metal::access::read> incoming [[texture(4)]],
    metal::texture2d<float, metal::access::read> motion [[texture(5)]],
    metal::texture2d<float, metal::access::read> position [[texture(6)]],
    metal::texture2d<float, metal::access::sample> history [[texture(7)]],
    metal::texture2d<float, metal::access::sample> state [[texture(8)]],
    metal::texture2d<float, metal::access::read> distances [[texture(9)]],
    metal::texture2d<uint, metal::access::read> object_ids [[texture(10)]],
    constant metal_accumulation& settings [[buffer(0)]],
    const device metal::float4x4* const previous_from_current [[buffer(1)]],
    constant uint& objects [[buffer(2)]],
    constant float& tolerance [[buffer(3)]],
    constant float3& eye [[buffer(4)]],
    constant float3& previous_eye [[buffer(5)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const float4 world = position.read(gid);
    const float4 expected = previous_world(float4(world.xyz, 1.0F), objects > 0U ? object_ids.read(gid).r : objects, previous_from_current, objects);
    const float reach = metal::distance(expected.xyz / expected.w, previous_eye);
    const auto agreement = [&](const uint2 at) {
        const float stored = distances.read(at).r;
        const float away = metal::abs(reach - stored);
        return world.w > 0.0F && stored > 0.0F && metal::isfinite(away) ? 1.0F - metal::smoothstep(0.5F * tolerance, tolerance, away) : 0.0F;
    };
    const shading::History held = shading::accumulated(settings, incoming, history, state, gid, shading::sample_position(gid) + motion.read(gid).xy, agreement);
    const float4 result(held.mean.rgb, incoming.read(gid).a);
    resolved.write(result, gid);
    resolved_state.write(held.state(), gid);
    resolved_distance.write(float4(world.w > 0.0F ? metal::distance(world.xyz, eye) : 0.0F), gid);
    output.write(result, gid);
}
