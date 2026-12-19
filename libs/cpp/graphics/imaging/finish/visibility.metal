#include <metal_stdlib>

#include "graphics/effects/viewport_operations.h"
#include "graphics/imaging/finish/visibility.h"
#include "graphics/imaging/grid.h"
#include "graphics/shading/filter.h"
#include "graphics/shading/geometry.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"

#pragma METAL fp math_mode(safe)

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto view_facing(const metal_camera_parameters camera, const float2 pixel) -> float3 {
    const float3 local = direction(camera.lens, window_of(camera.lens), pixel);
    return -safe_normalize((transform(camera.view_to_world) * float4(local, 0.0F)).xyz);
}

inline auto surface_normal(const metal::texture2d<float, metal::access::read> positions,
    const metal::texture2d<float, metal::access::read> normals,
    const uint has_normals,
    const uint2 p,
    const float3 center,
    const float3 facing) -> float3 {
    const float3 unit = sampled_normal(normals, p, has_normals != 0U);
    const bool usable = metal::length_squared(unit) > 0.0F && metal::abs(metal::dot(unit, facing)) > 0.02F;
    const auto derived = [&] {
        const float3 dx = shading::surface_delta(positions, p, center, int2(1, 0));
        const float3 dy = shading::surface_delta(positions, p, center, int2(0, 1));
        return safe_normalize(metal::cross(dy, dx));
    };
    const float3 normal = usable ? unit : derived();
    const float3 oriented = metal::select(normal, -normal, bool3(metal::dot(normal, facing) < 0.0F));
    return metal::length_squared(normal) > 0.0F ? oriented : facing;
}

inline auto horizon(const metal::texture2d<float, metal::access::read> positions,
    const float2 pixel,
    const float2 ray,
    const float3 center,
    const float3 normal,
    const float3 facing,
    const float2 reach,
    const float jitter,
    const uint steps) -> float {
    const uint2 extent = texture_extent(positions);
    return fold(0U, steps, 1U, -1.0F, [&](const uint index, const float highest) {
        const float fraction = (float(index) + jitter) / float(steps);
        const float2 point = metal::fma(ray, float2(fraction * fraction), pixel);
        const auto cosine = [&] {
            const float4 hit = positions.read(uint2(point));
            const float3 offset = hit.xyz - center;
            const float span = metal::fast::length(offset);
            const float toward = metal::dot(facing, offset);
            const float weight = metal::saturate(2.5F * (1.0F - span / reach.x)) * (1.0F - metal::smoothstep(0.5F * reach.y, reach.y, toward));
            return hit.w > 0.0F && metal::dot(normal, offset) > 0.01F * span ? metal::mix(-1.0F, metal::clamp(toward / span, -1.0F, 1.0F), weight) : -1.0F;
        };
        return shading::inside_extent(point, extent) ? metal::max(highest, cosine()) : highest;
    });
}

inline auto trace_shadow(const metal::texture2d<float, metal::access::read> positions,
    const metal_projection_parameters lens,
    const Window window,
    const metal::float3x3 rotation_view,
    const float3 camera_origin,
    const float2 origin_pixel,
    const float3 view_start,
    const float3 view_travel,
    const float self_bias,
    const float thickness,
    const uint steps,
    const float jitter) -> float {
    const uint2 extent = texture_extent(positions);
    const bool planar_depth = lens.kind == metal_projection_code_rectilinear || lens.kind == metal_projection_code_fitted || lens.kind == metal_projection_code_orthographic;
    const float3 view_z = rotation_view[2];
    return fold(
        0U,
        steps,
        1U,
        float2(0.0F, 1.0F),
        [&](const uint index, const float2 state) {
            const float held = state.x;
            const float fraction = (float(index) + jitter) / float(steps);
            const Projected projected_at = projected(lens, window, metal::fma(view_travel, float3(fraction), view_start));
            const bool visible = projected_at.depth > 0.0F && present(projected_at.point) && shading::inside_extent(projected_at.point, extent);
            const bool valid = visible && metal::length_squared(projected_at.point - origin_pixel) > 1.5625F;
            const float4 neighbor = valid ? positions.read(uint2(projected_at.point)) : float4(0.0F);
            const auto tested = [&]() -> float {
                const float3 offset = neighbor.xyz - camera_origin;
                const float neighbor_depth = planar_depth ? -metal::dot(offset, view_z) : view_depth(lens, offset * rotation_view);
                const float delta = projected_at.depth - neighbor_depth;
                const float within = metal::smoothstep(self_bias, self_bias + 0.2F * thickness, delta) * (1.0F - metal::smoothstep(0.65F * thickness, thickness, delta));
                return metal::max(held, within * (1.0F - metal::smoothstep(0.75F, 1.0F, fraction)));
            };
            const float next = neighbor.w > 0.0F ? tested() : held;
            return float2(next, float(!planar_depth || visible));
        },
        [](const float2 state) { return state.x < 0.999F && state.y != 0.0F; })
        .x;
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void render_occlusion(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const constant Render_occlusion& settings [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 p = grid_position(origin);
    const float4 center = positions.read(p);
    const auto shade = [&]() -> float4 {
        const float2 pixel = shading::sample_position(p);
        const float3 facing = view_facing(settings.camera, pixel);
        const float3 normal = surface_normal(positions, normals, settings.has_normals, p, center.xyz, facing);
        const float depth = camera_pixel(settings.camera, float4(center.xyz, 1.0F)).depth;
        const float2 jitter = shading::random_pixel(p, settings.seed);
        const uint slices = uint(settings.style.w);
        const float2 reach = settings.style.xy;
        const float integrated = fold(0U, slices, 1U, 0.0F, [&](const uint slice, const float total) {
            const float angle = (float(slice) + jitter.x) / float(slices);
            const float2 axis = float2(metal::fast::cospi(angle), metal::fast::sinpi(angle));
            const float3 step = world_point(settings.camera, pixel + axis, depth) - center.xyz;
            const float3 along = safe_normalize(step - facing * metal::dot(step, facing));
            const float3 across = metal::cross(along, facing);
            const float3 projected = normal - across * metal::dot(normal, across);
            const float extent = metal::fast::length(projected);
            const float bend = metal::saturate(safe_div(metal::dot(projected, facing), extent));
            const float tilt = metal::copysign(metal::fast::acos(bend), metal::dot(along, projected));
            const float2 ray = metal::clamp(safe_div(reach.x, metal::fast::length(step)), 1.0F, float(metal::max(positions.get_width(), positions.get_height()))) * axis;
            const auto arc = [&](const float cosine, const float side) __attribute__((always_inline)) {
                const float limit = tilt + metal::clamp(side * metal::fast::acos(cosine) - tilt, -M_PI_2_F, M_PI_2_F);
                return 0.25F * (bend + 2.0F * limit * metal::fast::sin(tilt) - metal::fast::cos(2.0F * limit - tilt));
            };
            const auto sample = [&](const float2 toward) __attribute__((always_inline)) { return horizon(positions, pixel, toward, center.xyz, normal, facing, reach, jitter.y, settings.steps); };
            return total + extent * (arc(sample(ray), 1.0F) + arc(sample(-ray), -1.0F));
        });
        const float visible = metal::saturate(safe_div(integrated, float(slices), 1.0F));
        return float4(1.0F - metal::powr(visible, settings.style.z), normal);
    };
    output.write(center.w > 0.0F ? shade() : float4(0.0F), p);
}

[[kernel]] void filter_occlusion(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> occlusion [[texture(1)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(2)]],
    const metal::texture2d<float, metal::access::read> source [[texture(3)]],
    const constant Filter_occlusion& filter [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 p = grid_position(origin);
    const float4 color = source.read(p);
    const float4 center = positions.read(p);
    const auto filtered = [&]() -> float {
        const float4 origin_coverage = occlusion.read(p);
        const float3 normal = origin_coverage.gba;
        constexpr uint side = 5U;
        constexpr int radius = int(side / 2U);
        const int stride = int(filter.stride);
        const float2 total = fold(0U, side * side, 2U, float2(0.0F), [&](const uint index, const float2 held) {
            const int2 delta = int2(index % side, index / side) - radius;
            const bool at_center = metal::all(delta == 0);
            const int2 point = int2(p) + delta * stride;
            const float4 neighbor = at_center ? center : clamped(positions, point);
            const auto accumulated = [&] {
                const float spatial = gaussian_weight(float(delta.x * delta.x + delta.y * delta.y), 1.35F);
                const float spread = filter.smoothing > 0.0F ? gaussian_weight(metal::length_squared(neighbor.xyz - center.xyz), filter.smoothing) : 1.0F;
                const float4 coverage = at_center ? origin_coverage : clamped(occlusion, point);
                const float3 neighbor_normal = coverage.gba;
                const float agreement = metal::length_squared(neighbor_normal) > 0.0F ? metal::saturate(metal::dot(neighbor_normal, normal)) : 1.0F;
                const float similar = filter.normal_power > 0.0F ? metal::fast::powr(agreement, filter.normal_power) : 1.0F;
                return held + float2(coverage.r, 1.0F) * (spatial * spread * similar);
            };
            return neighbor.w >= 1e-6F ? accumulated() : held;
        });
        return safe_div(total.x, total.y);
    };
    const float shade = center.w > 0.0F ? metal::saturate(filtered()) : 0.0F;
    output.write(float4(color.rgb * (1.0F - shade), color.a), p);
}

[[kernel]] void render_shadow(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<float, metal::access::read> source [[texture(3)]],
    const constant Render_shadow& settings [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 p = grid_position(origin);
    const float4 color = source.read(p);
    const float4 world = positions.read(p);
    const auto shade = [&]() -> float4 {
        const float2 pixel = shading::sample_position(p);
        const metal::float4x4 placed = transform(settings.camera.view_to_world);
        const metal::float3x3 rotation_view(placed[0].xyz, placed[1].xyz, placed[2].xyz);
        const float3 camera_origin = placed[3].xyz;
        const Window window = window_of(settings.camera.lens);
        const float3 facing = view_facing(settings.camera, pixel);
        const float3 normal = surface_normal(positions, normals, settings.has_normals, p, world.xyz, facing);
        const float center_depth = metal::max(view_depth(settings.camera.lens, (world.xyz - camera_origin) * rotation_view), 0.01F);
        const float4 tracing = settings.tracing;
        const float self_bias = metal::max(tracing.z, 0.0025F * center_depth);
        const float3 view_origin = (world.xyz + normal * self_bias - camera_origin) * rotation_view;
        const float2 jitter = shading::random_pixel(p, settings.seed ^ 0x53686164U);
        const auto sun = shading::basis(settings.sun.xyz);
        const float coverage = fold(0U, settings.samples, 1U, 0.0F, [&](const uint index, const float held) {
            const float2 random = shading::progressive_sample(index, jitter);
            const float3 direction = shading::cone_sample(sun, metal::mix(settings.sun.w, 1.0F, random.x), random.y);
            const float lit = metal::dot(direction, normal);
            const float sample = metal::dot(direction, settings.up.xyz) > 0.0F && lit > 0.0F ? metal::smoothstep(0.0F, 0.15F, lit)
                                                                                                   * trace_shadow(positions,
                                                                                                       settings.camera.lens,
                                                                                                       window,
                                                                                                       rotation_view,
                                                                                                       camera_origin,
                                                                                                       pixel,
                                                                                                       view_origin,
                                                                                                       (direction * tracing.x) * rotation_view,
                                                                                                       self_bias,
                                                                                                       tracing.y,
                                                                                                       settings.steps,
                                                                                                       random.y)
                                                                                             : 0.0F;
            return held + sample;
        });
        const float occluded = safe_div(coverage, float(settings.samples));
        return float4(color.rgb * (1.0F - tracing.w * occluded), color.a);
    };
    output.write(world.w > 0.0F ? shade() : color, p);
}
