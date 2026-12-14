#include <metal_stdlib>

#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/primitives.h"

#pragma METAL fp math_mode(relaxed)

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto depth_at(const metal::texture2d<float, metal::access::read> depth, const uint2 p) -> float { return depth.read(p).r; }

static inline auto depth_at(const metal::depth2d<float, metal::access::read> depth, const uint2 p) -> float { return depth.read(p); }

static inline auto greatest(const float4 value) -> float4 { return value; }

template <typename... Rest>
static inline auto greatest(const float4 value, const Rest... rest) -> float4 {
    return metal::max(value, greatest(rest...));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void image_pyramid_depth(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::depth2d<float, metal::access::read> depth [[texture(1)]], const uint2 gid [[thread_position_in_grid]]) {
    output.write(float4(depth_at(depth, gid), 0.0F, 0.0F, 1.0F), gid);
}

[[kernel]] void image_pyramid(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    constant uint& reduction [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const uint2 dimensions(source.get_width(), source.get_height());
    const uint2 target(output.get_width(), output.get_height());
    const float2 scale = float2(dimensions) / float2(target);
    const float2 lo = float2(gid) * scale;
    const float2 hi = lo + scale;
    const uint2 first = uint2(lo);
    const float sign = reduction == 1U ? -1.0F : 1.0F;
    const auto tap = [&](const uint index) {
        const uint2 at = first + uint2(index % 3U, index / 3U);
        const float2 extent = metal::max(metal::min(float2(at) + 1.0F, hi) - metal::max(float2(at), lo), 0.0F);
        const float weight = metal::all(at < dimensions) ? extent.x * extent.y : 0.0F;
        return weight > 0.0F ? source.read(at) * (reduction == 0U ? weight : sign) : float4(reduction == 0U ? 0.0F : -INFINITY);
    };
    const auto reduce = [&](const auto... index) { return reduction == 0U ? (... + tap(index)) / (scale.x * scale.y) : sign * greatest(tap(index)...); };
    output.write(metal::all(dimensions == 2U * target) ? reduce(0U, 1U, 3U, 4U) : reduce(0U, 1U, 2U, 3U, 4U, 5U, 6U, 7U, 8U), gid);
}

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
    const bool valid_id = id < objects;
    const float4 previous = previous_view_projection * (valid_id ? previous_from_current[id] * current : current);
    const bool valid = previous.w > 0.0F && metal::all(metal::isfinite(previous));
    const float2 reprojected = valid ? (previous.xy / previous.w * float2(0.5F, -0.5F) + 0.5F) * extent : center;
    const float alert = valid && metal::all(reprojected >= 0.0F) && metal::all(reprojected < extent) ? (valid_id ? reactivity[id] : 0.0F) : 1.0F;
    motion.write(float4(reprojected - center, 0.0F, 0.0F), gid);
    reactive.write(float4(metal::saturate(alert)), gid);
}

template [[host_name("frame_inputs")]] [[kernel]] decltype(frame_reprojection<metal::texture2d<float, metal::access::read>>) frame_reprojection<metal::texture2d<float, metal::access::read>>;
template [[host_name("frame_inputs_depth")]] [[kernel]] decltype(frame_reprojection<metal::depth2d<float, metal::access::read>>) frame_reprojection<metal::depth2d<float, metal::access::read>>;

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
    const float2 draw = unit_draws(pcg(uint3(gid, frame))).xy;
    const auto sector = [&](const auto slice) {
        const float2 direction = bearing(math_tau * (float(slice) + draw.x) / 4.0F) * radius.x;
        const auto at = [&](const float layer) { return int2(metal::round(direction * ((layer + draw.y) / 3.0F))); };
        const auto gather = [&](const int2 offset) {
            const float4 other = positions.read(edge, int2(gid), offset);
            const float3 delta = other.xyz - center.xyz;
            const float distance = metal::fast::length(delta);
            const float3 arrival = delta / metal::max(distance, FLT_MIN);
            const float3 emitter = safe_normalize(normals.read(edge, int2(gid), offset).xyz);
            const float facing = metal::saturate(metal::dot(normal, arrival));
            const float emitter_facing = metal::saturate(-metal::dot(emitter, arrival));
            const float falloff = metal::saturate(1.0F - distance / radius.y);
            return float4(lighting.read(edge, int2(gid), offset).rgb * facing * emitter_facing * falloff * falloff * float(other.w > 0.0F), facing * falloff);
        };
        const float4 near = gather(at(0.5F));
        const float4 mid = gather(at(1.5F));
        const float4 far = gather(at(2.5F));
        return near.rgb + mid.rgb * (1.0F - near.a) + far.rgb * (1.0F - metal::max(near.a, mid.a));
    };
    output.write(center.w > 0.0F ? float4((sector(0U) + sector(1U) + sector(2U) + sector(3U)) / 12.0F, center.w) : float4(float3(0.0F), center.w), gid);
}

[[kernel]] void bounce_light_resolve(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> resolved [[texture(1)]],
    metal::texture2d<float, metal::access::read> incoming [[texture(2)]],
    metal::texture2d<float, metal::access::read> motion [[texture(3)]],
    metal::texture2d<float, metal::access::read> position [[texture(4)]],
    metal::texture2d<float, metal::access::sample> history [[texture(5)]],
    metal::texture2d<float, metal::access::sample> previous_position [[texture(6)]],
    constant float2& temporal [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
    const float2 p = float2(gid) + 0.5F + motion.read(gid).xy;
    const float4 current = incoming.read(gid);
    const float4 world = position.read(gid);
    const bool held = world.w > 0.0F && metal::all(p >= 0.0F) && metal::all(p < float2(output.get_width(), output.get_height()));
    const float4 previous = held ? previous_position.sample(linear, p) : float4(0.0F);
    const float weight = previous.w > 0.0F ? temporal.x * (1.0F - metal::smoothstep(0.5F * temporal.y, temporal.y, metal::fast::distance(world.xyz, previous.xyz))) : 0.0F;
    const auto accumulated = [&] {
        const auto near = [&](const int2 offset) { return incoming.read(edge, int2(gid), offset).rgb; };
        const float3 up = near(int2(0, -1));
        const float3 left = near(int2(-1, 0));
        const float3 right = near(int2(1, 0));
        const float3 down = near(int2(0, 1));
        const float3 lo = metal::min(metal::min(current.rgb, up), metal::min3(left, right, down));
        const float3 hi = metal::max(metal::max(current.rgb, up), metal::max3(left, right, down));
        return metal::mix(current.rgb, metal::clamp(history.sample(linear, p).rgb, lo, hi), weight);
    };
    const float4 result(weight > 0.0F ? accumulated() : current.rgb, current.a);
    resolved.write(result, gid);
    output.write(result, gid);
}
