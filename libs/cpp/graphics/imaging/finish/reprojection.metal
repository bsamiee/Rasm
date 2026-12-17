#include <metal_stdlib>

#include "graphics/imaging/finish/reprojection.h"
#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/optics.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"

#pragma METAL fp math_mode(safe)

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constexpr metal::sampler image_linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
constexpr metal::sampler image_nearest(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::nearest);

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto inside_extent(const float2 pixel, const uint2 extent) -> bool { return metal::all(pixel >= 0.0F) && metal::all(pixel < float2(extent)); }

inline auto depth_sample(const metal::texture2d<float> depth, const float2 at) -> float { return float4(depth.sample(image_nearest, at)).x; }

inline auto world_ray(const metal_camera_parameters camera, const float2 at) -> float3 {
    return safe_normalize((transform(camera.view_to_world) * float4(direction(camera.lens, window_of(camera.lens), at), 0.0F)).xyz);
}

inline auto ggx_lobe(const float3 normal, const float3 view, const float3 base, const float roughness, const float4 source) -> float3 {
    const float3 light = safe_normalize(source.xyz);
    const float n_dot_l = metal::dot(normal, light);
    const auto lit = [&]() -> float3 {
        const float3 half_vec = safe_normalize(view + light);
        const float n_dot_v = metal::max(metal::dot(normal, view), 1e-4F);
        const float n_dot_h = metal::saturate(metal::dot(normal, half_vec));
        const float v_dot_h = metal::saturate(metal::dot(view, half_vec));
        const float alpha = metal::max(0.02F, roughness * roughness);
        const float broad = metal::min(metal::fast::sqrt(alpha * alpha + source.w * source.w), 1.0F);
        const float a2 = broad * broad;
        const float denom = n_dot_h * n_dot_h * (a2 - 1.0F) + 1.0F;
        const float ndf = a2 * M_1_PI_F / metal::max(denom * denom, 1e-5F);
        const float vis = 0.5F / metal::max(n_dot_l * metal::fast::sqrt(n_dot_v * n_dot_v * (1.0F - a2) + a2) + n_dot_v * metal::fast::sqrt(n_dot_l * n_dot_l * (1.0F - a2) + a2), 1e-5F);
        const float3 fresnel = metal::mix(float3(0.04F), float3(1.0F), fresnel_schlick(v_dot_h, 0.0F));
        const float3 diffuse = base * M_1_PI_F * (1.0F - fresnel);
        return (diffuse + fresnel * (ndf * vis)) * metal::min(n_dot_l, 1.0F);
    };
    return n_dot_l > 0.0F ? lit() : float3(0.0F);
}

inline auto relight_shadowed(const metal::texture2d<float> depth,
    const metal_camera_parameters camera,
    const float3 point,
    const float2 pixel,
    const float3 direction,
    const float trail,
    const float shadow_bias,
    const float limit) -> bool {
    const uint2 size = texture_extent(depth);
    const auto blocked = [&](const uint step) {
        const float fraction = float(step) / 8.0F;
        const Projected projected = camera_pixel(camera, float4(point + direction * (trail * fraction * fraction), 1.0F));
        const auto behind = [&]() {
            const float sampled = depth_sample(depth, projected.point);
            const float separation = projected.depth - sampled;
            return surface_depth(sampled) && separation > shadow_bias && separation < limit;
        };
        return projected.depth > 0.0F && present(projected.point) && inside_extent(projected.point, size) && metal::length_squared(projected.point - pixel) > 1.5F && behind();
    };
    return trail > 0.0F && (blocked(1U) || blocked(2U) || blocked(3U) || blocked(4U) || blocked(5U) || blocked(6U) || blocked(7U) || blocked(8U));
}

inline auto tile_position(const uint2 id, const uint at, const uint side) -> uint2 { return id * side + uint2(at % side, at / side); }

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void depth_relight(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float> depth [[texture(2)]],
    metal::texture2d<float, metal::access::read> normals [[texture(3)]],
    metal::texture2d<float, metal::access::read> albedo [[texture(4)]],
    metal::texture2d<float, metal::access::read> lights [[texture(5)]],
    const constant Depth_relight& record [[buffer(0)]],
    const constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 position [[thread_position_in_grid]]) {
    const uint2 id = grid_position(position, origin);
    const float4 original = source.read(id);
    const float2 at = float2(id) + 0.5F;
    const float center = depth_sample(depth, at);
    const auto illuminated = [&]() -> float4 {
        const float limit = metal::max(record.discontinuity, 0.1F * center);
        const auto neighbor = [&](const float2 step) {
            const float value = depth_sample(depth, at + step);
            return float2(value, surface_depth(value) ? metal::abs(value - center) : INFINITY);
        };
        const float2 x(1.0F, 0.0F);
        const float2 west = neighbor(-x);
        const float2 east = neighbor(x);
        const float2 north = neighbor(-x.yx);
        const float2 south = neighbor(x.yx);
        const float2 nearest = float2(metal::min(west.y, east.y), metal::min(north.y, south.y));
        const auto shaded = [&]() -> float4 {
            const float3 point = world_point(record.camera, at, center);
            const float3 facing = -world_ray(record.camera, at);
            const auto derived = [&] {
                const float3 across = west.y < east.y ? point - world_point(record.camera, at - x, west.x) : world_point(record.camera, at + x, east.x) - point;
                const float3 down = north.y < south.y ? point - world_point(record.camera, at - x.yx, north.x) : world_point(record.camera, at + x.yx, south.x) - point;
                return metal::cross(down, across);
            };
            const float3 stored = record.has_normals != 0U ? normals.read(id).xyz : float3(0.0F);
            const float3 unit = metal::all(metal::isfinite(stored)) && metal::length_squared(stored) > 1e-6F ? safe_normalize(stored) : float3(0.0F);
            const float3 axis = metal::length_squared(unit) > 0.0F && metal::abs(metal::dot(unit, facing)) > 0.02F ? unit : safe_normalize(derived());
            const float3 normal = metal::length_squared(axis) > 0.0F ? (metal::dot(axis, facing) < 0.0F ? -axis : axis) : facing;
            const float3 base = metal::saturate(record.has_albedo != 0U ? unpremultiply(albedo.read(id)).rgb : unpremultiply(original).rgb / record.prior_illumination);
            const float view_dot = metal::saturate(metal::dot(normal, facing));
            const float shadow_bias = metal::max(record.shadow_bias, 0.0025F * center);
            const auto contribute = [&](const uint index) -> float3 {
                const float4 location = lights.read(uint2(0U, index));
                const float4 emission = lights.read(uint2(1U, index));
                const float2 shape = lights.read(uint2(2U, index)).xy;
                const float range = location.w;
                const bool positioned = range > 0.0F;
                const float3 towards = positioned ? location.xyz - point : location.xyz;
                const float square = metal::length_squared(towards);
                const float distance = metal::fast::sqrt(square);
                const float3 light_dir = towards / metal::max(distance, FLT_MIN);
                const float window = metal::saturate(1.0F - square / (range * range));
                const float reach = positioned ? window * window / metal::max(1.0F, square) : 1.0F;
                const float trail = positioned ? metal::min(distance, shape.x) : shape.x;
                const float3 lobe = reach > 0.0F ? ggx_lobe(normal, facing, base, record.roughness, float4(light_dir, emission.w)) : float3(0.0F);
                const float rim = metal::mix(1.0F, (1.0F - view_dot) * (1.0F - view_dot), shape.y);
                return metal::any(lobe > 0.0F) && !relight_shadowed(depth, record.camera, point, at, light_dir, trail, shadow_bias, limit) ? reach * rim * emission.xyz * lobe : float3(0.0F);
            };
            const auto gathered = [&](const auto& self, const uint index, const float3 sum) -> float3 {
                if (index == record.lights) {
                    return sum;
                }
                [[clang::musttail]] return self(self, index + 1U, sum + contribute(index));
            };
            const float edge = 1.0F - metal::smoothstep(0.65F * limit, limit, metal::max(nearest.x, nearest.y));
            return float4(original.rgb + edge * original.a * gathered(gathered, 0U, float3(0.0F)), original.a);
        };
        return metal::all(nearest < limit) ? shaded() : original;
    };
    output.write(original.a > 0.0F && surface_depth(center) ? illuminated() : original, id);
}

[[kernel]] void camera_velocity(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> depth [[texture(1)]],
    const constant Camera_velocity& record [[buffer(0)]],
    const constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 position [[thread_position_in_grid]]) {
    const uint2 id = grid_position(position, origin);
    const float2 at = float2(id) + 0.5F;
    const float center = depth_sample(depth, at);
    const float2 previous =
        surface_depth(center) ? camera_pixel(record.previous, float4(world_point(record.current, at, center), 1.0F)).point : distant(record.previous, world_ray(record.current, at)).point;
    const float2 offset = record.blur.shutter * (previous - at);
    const float speed = metal::fast::length(offset);
    output.write(present(previous) ? float4(offset * metal::min(1.0F, record.blur.reach / metal::max(speed, FLT_MIN)), 1.0F, 0.0F) : float4(0.0F), id);
}

[[kernel]] void camera_motion_maximum(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> velocity [[texture(1)]],
    metal::texture2d<float> depth [[texture(2)]],
    const constant Camera_blur& blur [[buffer(0)]],
    const constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 position [[thread_position_in_grid]]) {
    const uint2 id = grid_position(position, origin);
    const uint2 extent = texture_extent(velocity);
    const uint count = blur.tile * blur.tile;
    const auto fastest = [&](const auto& self, const float4 held, const uint step) -> float4 {
        const uint2 at = tile_position(id, step, blur.tile);
        const float4 candidate = metal::all(at < extent) ? float4(velocity.read(at).xyz, float(step)) : float4(0.0F);
        const float4 next = metal::length_squared(candidate.xy) > metal::length_squared(held.xy) ? candidate : held;
        return step + 1U < count ? self(self, next, step + 1U) : next;
    };
    const float4 chosen = fastest(fastest, float4(0.0F), 0U);
    const float peak_depth = depth_sample(depth, float2(tile_position(id, uint(chosen.w), blur.tile)) + 0.5F);
    output.write(float4(chosen.xy, surface_depth(peak_depth) ? peak_depth : INFINITY, chosen.z), id);
}

[[kernel]] void camera_motion_blur(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> velocity [[texture(2)]],
    metal::texture2d<float, metal::access::read> maximum [[texture(3)]],
    metal::texture2d<float> depth [[texture(4)]],
    const constant Camera_blur& blur [[buffer(0)]],
    const constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 position [[thread_position_in_grid]]) {
    const uint2 id = grid_position(position, origin);
    const float3 center = velocity.read(id).xyz;
    const float2 at = float2(id) + 0.5F;
    const float4 original = source.sample(image_nearest, at);
    const auto blurred = [&]() -> float4 {
        const float raw_center = depth_sample(depth, at);
        const float center_depth = surface_depth(raw_center) ? raw_center : INFINITY;
        const int2 tile = int2(id / blur.tile);
        const auto strongest_of = [&](const auto& self, const float2 held, const uint step) -> float2 {
            const float4 candidate = clamped(maximum, tile + int2(int(step % 3U) - 1, int(step / 3U) - 1));
            const float limit = metal::max(blur.discontinuity, 0.08F * metal::min(center_depth, candidate.z));
            const bool visible = candidate.w > 0.0F && (!metal::isfinite(center_depth) || candidate.z <= center_depth + limit);
            const float2 selected = visible && metal::length_squared(candidate.xy) > metal::length_squared(held) ? candidate.xy : held;
            return step < 8U ? self(self, selected, step + 1U) : selected;
        };
        const float2 strongest = strongest_of(strongest_of, center.xy, 0U);
        const float peak_speed = metal::fast::length(strongest);
        const float own_speed = metal::fast::length(center.xy);
        const float divergence = metal::saturate(metal::fast::length(strongest - center.xy) / metal::max(peak_speed, FLT_MIN));
        const float2 streak = metal::mix(strongest, center.xy, divergence * metal::smoothstep(0.25F, 1.5F, own_speed));
        const float length = metal::fast::length(streak);
        const uint count = metal::min(blur.taps, metal::max(8U, 2U * uint(metal::ceil(length))));
        const float jitter = unit_draws(int4(int2(id), 0, 0), 0x4D6F7469U).x;
        const auto tap = [&](const float2 p, const float t) -> float {
            const float3 sampled = clamped(velocity, int2(metal::floor(p))).xyz;
            const float raw_tap = depth_sample(depth, p);
            const float tap_depth = surface_depth(raw_tap) ? raw_tap : INFINITY;
            const float near = metal::min(center_depth, tap_depth);
            const float limit = metal::isfinite(near) ? metal::max(blur.discontinuity, 0.08F * near) : blur.discontinuity;
            const bool both_sky = !metal::isfinite(center_depth) && !metal::isfinite(tap_depth);
            const float separation = both_sky ? 0.0F : tap_depth - center_depth;
            const float occlusion = separation <= 0.0F ? 1.0F : 1.0F - metal::smoothstep(0.25F * limit, limit, separation);
            const float supported = 1.0F - metal::smoothstep(0.5F, 1.5F, metal::fast::length(p - at) - metal::fast::length(sampled.xy) * 0.5F);
            const float coverage = separation < 0.0F ? supported : metal::max(supported, 1.0F - divergence);
            return sampled.z * occlusion * coverage * (1.0F - metal::abs(2.0F * t - 1.0F) * 0.35F);
        };
        const float center_weight = 1.0F / metal::max(length, 1.0F);
        const auto accumulated = [&](const auto& self, const float4 color, const float total, const uint step) -> float4 {
            const float t = (float(step) + jitter) / float(count);
            const float2 p = at + (t - 0.5F) * streak;
            const float weight = inside_extent(p, texture_extent(depth)) ? tap(p, t) : 0.0F;
            const float4 gathered = weight > 0.0F ? color + source.sample(image_linear, p) * weight : color;
            return step + 1U < count ? self(self, gathered, total + weight, step + 1U) : gathered / (total + weight);
        };
        return length > 0.25F ? accumulated(accumulated, original * center_weight, center_weight, 0U) : original;
    };
    output.write(center.z > 0.0F && blur.taps > 1U ? blurred() : original, id);
}
