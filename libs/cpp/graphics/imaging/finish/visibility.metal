#include <metal_stdlib>

#include "graphics/imaging/finish/visibility.h"
#include "graphics/shading/filter.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"

#pragma METAL fp math_mode(safe)

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto inside_extent(const float2 pixel, const uint2 extent) -> bool { return metal::all(pixel >= 0.0F) && metal::all(pixel < float2(extent)); }

inline auto view_facing(const metal_camera_parameters camera, const float2 pixel) -> float3 {
    const float3 local = direction(camera.lens, window_of(camera.lens), pixel);
    return -safe_normalize((transform(camera.view_to_world) * float4(local, 0.0F)).xyz);
}

inline auto tangent_axis(const float3 axis) -> float3 { return safe_normalize(metal::cross(metal::abs(axis.z) < 0.875F ? float3(0.0F, 0.0F, 1.0F) : float3(0.0F, 1.0F, 0.0F), axis)); }

inline auto derived_normal(const metal::texture2d<float, metal::access::read> positions, const uint2 p, const float3 center, const float3 facing) -> float3 {
    const auto span = [&](const int2 step) {
        const float4 next = clamped(positions, int2(p) + step);
        const float4 prev = clamped(positions, int2(p) - step);
        const float3 forward = next.xyz - center;
        const float3 backward = center - prev.xyz;
        const float2 squared(metal::length_squared(forward), metal::length_squared(backward));
        const float2 lengths = metal::select(float2(INFINITY), squared, float2(next.w, prev.w) > 0.0F && squared > 0.0F);
        return metal::isfinite(metal::min(lengths.x, lengths.y)) ? (lengths.x <= lengths.y ? forward : backward) : float3(0.0F);
    };
    const float3 normal = safe_normalize(metal::cross(span(int2(0, 1)), span(int2(1, 0))));
    return metal::length_squared(normal) > 0.0F ? (metal::dot(normal, facing) < 0.0F ? -normal : normal) : facing;
}

inline auto surface_normal(const metal::texture2d<float, metal::access::read> positions,
    const metal::texture2d<float, metal::access::read> normals,
    const uint has_normals,
    const uint2 p,
    const float3 center,
    const float3 facing) -> float3 {
    const float3 stored = has_normals != 0U ? normals.read(p).xyz : float3(0.0F);
    const float3 unit = metal::all(metal::isfinite(stored)) && metal::length_squared(stored) > 1e-6F ? safe_normalize(stored) : float3(0.0F);
    const bool usable = metal::length_squared(unit) > 0.0F && metal::abs(metal::dot(unit, facing)) > 0.02F;
    return usable ? (metal::dot(unit, facing) < 0.0F ? -unit : unit) : derived_normal(positions, p, center, facing);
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
    const auto march = [&](const auto& self, const uint index, const float highest) -> float {
        const float fraction = (float(index) + jitter) / float(steps);
        const float2 point = metal::fma(ray, float2(fraction * fraction), pixel);
        const auto cosine = [&] {
            const float4 hit = positions.read(uint2(point));
            const float3 offset = hit.xyz - center;
            const float span = metal::fast::length(offset);
            const float toward = metal::dot(facing, offset);
            const float weight = metal::saturate(2.5F * (1.0F - span / reach.x)) * (1.0F - metal::smoothstep(0.5F * reach.y, reach.y, toward));
            return hit.w > 0.0F && metal::dot(normal, offset) > 0.01F * span ? metal::mix(-1.0F, toward / span, weight) : -1.0F;
        };
        const float next = inside_extent(point, extent) ? metal::max(highest, cosine()) : highest;
        return index + 1U < steps ? self(self, index + 1U, next) : next;
    };
    return march(march, 0U, -1.0F);
}

inline auto progressive_sample(const uint index, const float2 scramble) -> float2 {
    return metal::fract(scramble + float2(float(index) * 0.6180339887498948F, float(metal::reverse_bits(index)) * 0x1p-32F));
}

inline auto cone_direction(const float3 axis, const float cosine, const float azimuth) -> float3 {
    const float3 tangent = tangent_axis(axis);
    const float3 bitangent = metal::cross(axis, tangent);
    const float radial = metal::fast::sqrt(metal::max(0.0F, (1.0F - cosine) * (1.0F + cosine)));
    return metal::float3x3(tangent, bitangent, axis) * float3(radial * metal::fast::cospi(2.0F * azimuth), radial * metal::fast::sinpi(2.0F * azimuth), cosine);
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
    const auto march = [&](const auto& self, const uint index, const float held) -> float {
        const float fraction = (float(index) + jitter) / float(steps);
        const Projected projected_at = projected(lens, window, metal::fma(view_travel, float3(fraction), view_start));
        const auto tested = [&]() -> float {
            const float4 neighbor = positions.read(uint2(projected_at.point));
            const auto hit = [&]() -> float {
                const float3 offset = neighbor.xyz - camera_origin;
                const float neighbor_depth = planar_depth ? -metal::dot(offset, view_z) : view_depth(lens, offset * rotation_view);
                const float delta = projected_at.depth - neighbor_depth;
                const float within = metal::smoothstep(self_bias, self_bias + 0.2F * thickness, delta) * (1.0F - metal::smoothstep(0.65F * thickness, thickness, delta));
                return metal::max(held, within * (1.0F - metal::smoothstep(0.75F, 1.0F, fraction)));
            };
            return neighbor.w > 0.0F ? hit() : held;
        };
        const bool visible = projected_at.depth > 0.0F && present(projected_at.point) && inside_extent(projected_at.point, extent);
        const bool valid = visible && metal::length_squared(projected_at.point - origin_pixel) > 1.5625F;
        const float next = valid ? tested() : held;
        return index + 1U < steps && (!planar_depth || visible) && next < 0.999F ? self(self, index + 1U, next) : next;
    };
    return march(march, 0U, 0.0F);
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void render_occlusion(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const constant Render_occlusion& settings [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 p = grid_position(within, origin);
    const float4 center = positions.read(p);
    const auto shade = [&]() -> float4 {
        const float2 pixel = float2(p) + 0.5F;
        const float3 facing = view_facing(settings.camera, pixel);
        const float3 normal = surface_normal(positions, normals, settings.has_normals, p, center.xyz, facing);
        const float depth = camera_pixel(settings.camera, float4(center.xyz, 1.0F)).depth;
        const float2 jitter = unit_draws(int4(int2(p), 0, 0), settings.seed).xy;
        const uint slices = uint(settings.style.w);
        const float2 reach = settings.style.xy;
        const auto fold = [&](const auto& self, const uint slice, const float total) -> float {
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
            const float sum = total + extent * (arc(sample(ray), 1.0F) + arc(sample(-ray), -1.0F));
            return slice + 1U < slices ? self(self, slice + 1U, sum) : sum;
        };
        const float visible = metal::saturate(fold(fold, 0U, 0.0F) / float(slices));
        return float4(1.0F - metal::powr(visible, settings.style.z), normal);
    };
    output.write(center.w > 0.0F ? shade() : float4(0.0F), p);
}

[[kernel]] void filter_occlusion(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> occlusion [[texture(1)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(2)]],
    const metal::texture2d<float, metal::access::read> source [[texture(3)]],
    const constant Filter_occlusion& filter [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 p = grid_position(within, origin);
    const float4 color = source.read(p);
    const float4 center = positions.read(p);
    const auto filtered = [&]() -> float {
        const float3 normal = occlusion.read(p).gba;
        const int stride = int(filter.stride);
        const auto tap = [&](const int index) {
            const int2 delta = int2(index % 5 - 2, index / 5 - 2);
            const int2 point = int2(p) + delta * stride;
            const float4 neighbor = clamped(positions, point);
            const float spatial = gaussian_weight(float(delta.x * delta.x + delta.y * delta.y), 1.35F);
            const float spread = filter.smoothing > 0.0F ? gaussian_weight(metal::length_squared(neighbor.xyz - center.xyz), filter.smoothing) : 1.0F;
            const float4 coverage = clamped(occlusion, point);
            const float3 neighbor_normal = coverage.gba;
            const float agreement = metal::length_squared(neighbor_normal) > 0.0F ? metal::saturate(metal::dot(neighbor_normal, normal)) : 1.0F;
            const float similar = filter.normal_power > 0.0F ? metal::fast::powr(agreement, filter.normal_power) : 1.0F;
            const float weight = spatial * spread * similar * metal::step(1e-6F, neighbor.w);
            return float2(coverage.r, 1.0F) * weight;
        };
        const auto fold = [&](const auto& self, const int index, const float2 total) -> float2 { return index < 25 ? self(self, index + 2, total + tap(index)) : total; };
        const float2 total = fold(fold, 0, float2(0.0F));
        return total.x / total.y;
    };
    const float shade = center.w > 0.0F ? metal::saturate(filtered()) : 0.0F;
    output.write(float4(color.rgb * (1.0F - shade), color.a), p);
}

[[kernel]] void render_shadow(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<float, metal::access::read> source [[texture(3)]],
    const constant Render_shadow& settings [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 p = grid_position(within, origin);
    const float4 color = source.read(p);
    const float4 world = positions.read(p);
    const auto shade = [&]() -> float4 {
        const float2 pixel = float2(p) + 0.5F;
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
        const float2 jitter = unit_draws(int4(int2(p), 0, 0), 0x53686164U).xy;
        const auto fold = [&](const auto& self, const uint index, const float held) -> float {
            const float2 random = progressive_sample(index, jitter);
            const float3 direction = cone_direction(settings.sun.xyz, metal::mix(settings.sun.w, 1.0F, random.x), random.y);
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
            return index + 1U < settings.samples ? self(self, index + 1U, held + sample) : held + sample;
        };
        const float occluded = fold(fold, 0U, 0.0F) / float(settings.samples);
        return float4(color.rgb * (1.0F - tracing.w * occluded), color.a);
    };
    output.write(world.w > 0.0F ? shade() : color, p);
}
