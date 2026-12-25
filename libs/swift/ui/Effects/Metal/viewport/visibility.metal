#include "graphics/effects/viewport_operations.h"
#include "graphics/shading/medium.h"
#include "graphics/shading/optics.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto depth_crease(const metal::texture2d<float, metal::access::read> positions, const shader_view_camera view, const uint2 p, const float depth, const int radius) -> float {
    const auto difference = [&](const int2 offset) {
        const float d = viewport::positive_depth(view, clamped(positions, int2(p) + radius * offset));
        return metal::isfinite(d) ? metal::max(depth - metal::fast::log2(d), 0.0F) : 0.0F;
    };
    const float4 axial(difference(int2(-1, 0)), difference(int2(1, 0)), difference(int2(0, -1)), difference(int2(0, 1)));
    const float4 diagonal(difference(int2(-1, -1)), difference(int2(-1, 1)), difference(int2(1, -1)), difference(int2(1, 1)));
    return metal::dot(axial + diagonal, 0.125F);
}

static inline auto trace_reflection(const metal::texture2d<float, metal::access::read> pyramid, const shader_view_camera view, const shading::Ray_segment ray, const uint2 source, const float reach, const float thickness, const uint steps)
    -> float4 {
    const uint2 size = texture_extent(pyramid);
    const uint max_mip = pyramid.get_num_mip_levels() - 1U;
    const float4 clip_start = view.projection * float4(ray.origin, 1.0F);
    const float4 clip_travel = view.projection * float4(ray.direction, 0.0F);
    const float2 depths(viewport::view_depth(view, ray.origin), metal::dot(ray.direction, view.forward));
    const float2 direction = (clip_travel.xy * clip_start.w - clip_start.xy * clip_travel.w) * float2(1.0F, -1.0F);
    const float2 toward = metal::select(float2(-INFINITY), float2(INFINITY), direction >= 0.0F);
    const float4 result = fold(
        0U,
        steps * 2U,
        1U,
        float4(0.0F),
        [&](const uint, const float4 held) {
            const float distance = held.x;
            const uint mip = uint(held.y);
            const float4 clip = clip_start + distance * clip_travel;
            const float4 projected = shading::on_screen(clip, size);
            const float2 pixel = metal::select(projected.xy, metal::nextafter(projected.xy, toward), direction != 0.0F);
            const bool active = distance < reach && clip.w > 0.0F && clip.z >= 0.0F && clip.z <= clip.w && shading::inside_extent(pixel, size);
            const viewport::Mip_grid grid{size, mip};
            const uint2 cell = grid.cell(active ? uint2(pixel) : uint2(0U));
            const float nearest = active ? pyramid.read(cell, mip).r : INFINITY;
            const auto cell_exit = [&] {
                const uint4 bounds = grid.bounds(cell);
                const float2 wall = shading::clip_to_ndc(float2(metal::select(bounds.xy, bounds.zw, direction > 0.0F)), float2(size));
                const float2 delta = safe_div(wall * clip.w - clip.xy, clip_travel.xy - wall * clip_travel.w, float2(INFINITY));
                const float2 forward = metal::select(float2(INFINITY), delta, direction != 0.0F && delta >= 0.0F);
                const float near_exit = clip_travel.z < 0.0F ? -clip.z / clip_travel.z : INFINITY;
                const float far_exit = clip_travel.z > clip_travel.w ? (clip.w - clip.z) / (clip_travel.z - clip_travel.w) : INFINITY;
                return metal::min(reach, distance + metal::min(metal::min(forward.x, forward.y), metal::min(near_exit, far_exit)));
            };
            const float exit = active ? cell_exit() : distance;
            const float2 path = metal::fma(float2(depths.y), float2(distance, exit), float2(depths.x));
            const bool behind = active && metal::isfinite(nearest) && metal::max(path.x, path.y) >= nearest;
            const bool hit = behind && mip == 0U && metal::any(cell != source) && metal::min(path.x, path.y) <= nearest + thickness;
            const auto intersection = [&] {
                const float edge = metal::clamp(path.x, nearest, nearest + thickness);
                const float travel = metal::clamp(distance + safe_div(edge - path.x, depths.y), distance, exit);
                const float2 at = shading::on_screen(clip_start + travel * clip_travel, size).xy;
                return float4(at, travel, 1.0F);
            };
            const bool refine = behind && mip > 0U;
            const uint next_mip = refine ? mip - 1U : metal::min(mip + 1U, max_mip);
            const float next_distance = refine ? distance : metal::nextafter(exit, INFINITY);
            return hit ? intersection() : active ? float4(next_distance, float(next_mip), 0.0F, 0.0F) : float4(0.0F, 0.0F, 0.0F, -1.0F);
        },
        [](const float4 held) { return held.w == 0.0F; });
    return result.w > 0.0F ? result : float4(0.0F);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void viewport_ambient_occlusion(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const constant shader_ambient_occlusion& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const shader_view_camera view = settings.camera;
    const uint2 size = texture_extent(positions);
    const auto unproject = [&](const float2 pixel, const float depth) { return viewport::unproject(view, size, float3(pixel, depth)); };
    const auto project = [&](const float3 world) { return viewport::project(view, size, world).xy; };
    const metal_occlusion_parameters parameters{metal::max(settings.radius, 1e-5F),
        metal::max(settings.thickness, 1e-6F),
        metal::max(settings.strength, 0.0F),
        metal::clamp(settings.slices, 1U, 8U),
        metal::clamp(settings.steps, 1U, 16U),
        settings.sequence};
    output.write(float4(shading::ambient_occlusion(positions, normals, p, parameters, unproject, project)), p);
}

[[kernel]] void viewport_occlusion_filter(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> occlusion [[texture(1)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(2)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(3)]],
    const constant shader_ambient_occlusion& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float4 filter(metal::max(settings.filter_distance, 1e-6F), metal::max(settings.filter_sharpness, 0.01F), float(metal::clamp(settings.filter_stride, 1U, 64U)), 0.0F);
    output.write(float4(shading::filtered_occlusion(occlusion, positions, normals, p, filter)), p);
}

[[kernel]] void viewport_cavity_shade(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<float, metal::access::read> color [[texture(3)]],
    const constant shader_cavity_shade& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const shader_view_camera view = settings.camera;
    const float limit = metal::max(settings.maximum_depth, 1e-6F);
    const float4 center = positions.read(p);
    const float4 base = color.read(p);
    const auto shade = [&]() {
        const int radius = int(metal::clamp(settings.stride, 1U, 64U));
        const float depth = viewport::view_depth(view, center.xyz);
        const float3 normal = shading::unit(normals.read(p).xyz);
        const auto feature = [&](const int2 axis) {
            const auto sample = [&](const int2 direction) {
                const int2 at = int2(p) + radius * direction;
                const float4 point = clamped(positions, at);
                const float difference = depth - viewport::positive_depth(view, point);
                const float gap = difference > 0.0F && difference < limit ? difference / limit : 0.0F;
                const bool adjacent = point.w > 0.0F && metal::abs(difference) < limit;
                const float response = adjacent ? metal::dot(shading::unit(clamped(normals, at).xyz) - normal, shading::unit(point.xyz - center.xyz)) : 0.0F;
                return float2(response, gap);
            };
            return sample(axis) + sample(-axis);
        };
        const float2 measured = feature(int2(1, 0)) + feature(int2(0, 1));
        const float ridge = metal::saturate(0.5F * metal::max(measured.x, 0.0F) * metal::max(settings.ridge_gain, 0.0F));
        const float valley = metal::saturate((0.5F * metal::max(-measured.x, 0.0F) + 0.25F * measured.y) * metal::max(settings.valley_gain, 0.0F));
        return float4(metal::mix(base.rgb * (1.0F - valley), float3(base.a), ridge), base.a);
    };
    output.write(center.w > 0.0F ? shade() : base, p);
}

[[kernel]] void viewport_eye_dome_shade(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> color [[texture(2)]],
    const constant shader_eye_dome& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const shader_view_camera view = settings.camera;
    const float4 base = color.read(p);
    const float center = viewport::positive_depth(view, positions.read(p));
    const float influence = metal::saturate(settings.long_range_influence);
    const uint2 radii = metal::clamp(uint2(settings.short_radius, settings.long_radius), uint2(1U), uint2(128U));
    const auto shade = [&]() {
        const float depth = metal::fast::log2(center);
        const float foreground = influence < 1.0F || radii.x == radii.y ? depth_crease(positions, view, p, depth, int(radii.x)) : 0.0F;
        const float surround = influence > 0.0F && radii.x != radii.y ? depth_crease(positions, view, p, depth, int(radii.y)) : foreground;
        const float gain = metal::fast::exp2(-settings.strength * metal::mix(foreground, surround, influence));
        return float4(gain * base.rgb, base.a);
    };
    output.write(settings.strength > 0.0F && metal::isfinite(center) ? shade() : base, p);
}

[[kernel]] void viewport_contact_shadow(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const constant shader_contact_shadow& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const shader_view_camera view = settings.camera;
    const float4 center = positions.read(p);
    const float3 light = settings.light;
    const float3 normal = shading::unit(normals.read(p).xyz);
    const uint2 size = texture_extent(positions);
    const auto depth = [&](const float3 point) { return viewport::view_depth(view, point); };
    const auto project = [&](const float3 point) {
        const float4 projected = viewport::project(view, size, point);
        const bool origin = metal::all(metal::floor(projected.xy) == float2(p));
        return float4(projected.xy, depth(point), origin ? 0.0F : projected.w);
    };
    const float3 start = center.xyz + normal * metal::max(settings.normal_bias, 0.0F);
    const float jitter = shading::random_pixel(p, settings.sequence).x;
    const auto shadow = [&]() {
        const uint steps = metal::clamp(settings.steps, 1U, 32U);
        const float3 travel = light * metal::max(settings.length, 1e-6F);
        return shading::contact_occlusion(
            positions, start, travel, metal::max(settings.thickness, 1e-6F), metal::clamp(settings.fade_from, 0.0F, 0.999F), steps, jitter, project, depth, metal::saturate(settings.depth_fade));
    };
    output.write(float4(center.w > 0.0F && metal::dot(normal, light) > 0.0F ? shadow() : 0.0F), p);
}

[[kernel]] void viewport_occluded_ghost(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> scene [[texture(1)]],
    const metal::texture2d<float, metal::access::read> selected [[texture(2)]],
    const constant shader_occluded_ghost& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const shader_view_camera view = settings.camera;
    const float4 part = selected.read(p);
    const float depth = viewport::positive_depth(view, scene.read(p));
    const float part_depth = viewport::positive_depth(view, part);
    const float relative = (part_depth - depth) / metal::max(depth, 1e-5F);
    const float spacing = metal::max(settings.spacing, 1.0F);
    const int width = int(metal::clamp(settings.outline_width, 1U, 64U));
    const auto marked = [&]() {
        const float2 point = shading::sample_position(p) / spacing;
        const float dotted = metal::saturate(0.5F + (metal::clamp(settings.dot_radius, 0.0F, M_SQRT1_2_F) - metal::fast::length(point - metal::round(point))) * spacing);
        const auto edge = [&](const int2 axis) { return clamped(selected, int2(p) + axis * width).w; };
        return part.w * metal::max(dotted, 1.0F - metal::min(metal::min(edge(int2(1, 0)), edge(int2(-1, 0))), metal::min(edge(int2(0, 1)), edge(int2(0, -1)))));
    };
    const float coverage = metal::isfinite(depth) && metal::isfinite(part_depth) && relative > metal::max(settings.relative_depth_bias, 0.0F) ? marked() : 0.0F;
    output.write(shading::with_coverage(settings.tint, coverage), p);
}

[[kernel]] void viewport_history_resolve(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> current [[texture(1)]],
    const metal::texture2d<float, metal::access::read> world [[texture(2)]],
    const metal::texture2d<float, metal::access::read> previous [[texture(3)]],
    const metal::texture2d<float, metal::access::read> previous_world [[texture(4)]],
    const constant shader_view_history& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float4 present = current.read(p);
    const float4 position = world.read(p);
    const float4 stored = previous_world.read(p);
    const float limit = settings.disocclusion_distance;
    const bool still = position.w > 0.0F && stored.w > 0.0F && metal::distance_squared(position.xyz, stored.xyz) < limit * limit;
    output.write(still ? metal::mix(previous.read(p), present, settings.weight) : present, p);
}

[[kernel]] void viewport_motion(const metal::texture2d<float, metal::access::write> motion [[texture(0)]],
    const metal::texture2d<float, metal::access::write> depth [[texture(1)]],
    const metal::texture2d<float, metal::access::read> world [[texture(2)]],
    const constant shader_view_motion& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float4 position = world.read(p);
    const float4 clip = settings.current * float4(position.xyz, 1.0F);
    const float4 prior = settings.previous * float4(position.xyz, 1.0F);
    const bool covered = position.w > 0.0F && clip.w > 0.0F;
    const float2 travel = covered && prior.w > 0.0F ? (prior.xy / prior.w - clip.xy / clip.w) * float2(0.5F, -0.5F) * float2(texture_extent(world)) : float2(0.0F);
    motion.write(float4(travel, 0.0F, 0.0F), p);
    depth.write(float4(covered ? metal::saturate(clip.z / clip.w) : 1.0F), p);
}

[[kernel]] void viewport_depth_base(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const constant shader_view_camera& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    output.write(float4(viewport::positive_depth(settings, positions.read(p))), p);
}

[[kernel]] void viewport_ground_reflection(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<float, metal::access::read> depth_pyramid [[texture(3)]],
    const metal::texture2d<float, metal::access::sample> color_pyramid [[texture(4)]],
    const constant shader_ground_reflection& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    constexpr metal::sampler blurred(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear, metal::mip_filter::linear);
    const shader_view_camera view = settings.camera;
    const shader_view_plane ground = settings.plane;
    const float4 surface = positions.read(p);
    const float reach = metal::max(settings.maximum_distance, 1e-5F);
    const float thickness = metal::max(settings.thickness, 1e-6F);
    const float edge_fade = metal::clamp(settings.edge_fade, 0.0F, 0.5F);
    const float fade_start = metal::saturate(settings.distance_fade_start);
    const uint2 size = texture_extent(positions);
    const float3 orientation = metal::cross(ground.across, ground.up);
    const float3 normal = shading::unit(normals.read(p).xyz);
    const bool floor = surface.w > 0.0F && metal::abs(metal::dot(surface.xyz - ground.origin, orientation)) < metal::max(settings.plane_tolerance, 1e-5F) && metal::length_squared(normal) > 0.5F
                       && metal::abs(metal::dot(normal, orientation)) >= metal::saturate(settings.normal_alignment);
    const float4 environment = premultiply(settings.environment);
    const auto reflected = [&]() {
        const float3 incident = viewport::view_ray(view, size, shading::sample_position(p)).direction;
        const shading::Ray_segment ray = {shading::lifted(surface.xyz, normal, metal::max(settings.normal_bias, 0.0F)), metal::reflect(incident, normal)};
        const float4 hit = trace_reflection(depth_pyramid, view, ray, p, reach, thickness, metal::clamp(settings.steps, 8U, 128U));
        const auto shade = [&]() {
            const float2 uv = hit.xy / float2(size);
            const float margin = metal::min(metal::min(uv.x, uv.y), 1.0F - metal::max(uv.x, uv.y));
            const float edge = edge_fade > 0.0F ? metal::smoothstep(0.0F, edge_fade, margin) : 1.0F;
            const float mip = metal::fast::log2(1.0F + metal::saturate(settings.roughness) * hit.z / thickness);
            const float4 color = color_pyramid.sample(blurred, uv, metal::level(mip));
            const float fade = fade_start < 1.0F ? 1.0F - metal::smoothstep(fade_start, 1.0F, hit.z / reach) : 1.0F;
            return metal::mix(environment, color, edge * fade);
        };
        const float4 reflection = hit.w > 0.0F ? shade() : environment;
        const float facing = metal::saturate(-metal::dot(incident, normal));
        const float fresnel = fresnel_schlick(facing, metal::saturate(settings.reflectance));
        return reflection * (fresnel * surface.w);
    };
    output.write(floor ? reflected() : float4(0.0F), p);
}
