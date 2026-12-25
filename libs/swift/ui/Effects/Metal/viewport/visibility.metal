#include "graphics/effects/viewport_operations.h"
#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/shading/optics.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/visibility.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto depth_crease(const metal::depth2d<float, metal::access::read> scene, const shader_view_camera view, const uint2 p, const float depth, const int radius) -> float {
    const uint2 size = texture_extent(scene);
    const auto nearer = [&](const int tap) {
        const uint2 at = uint2(metal::clamp(int2(p) + radius * int2(tap % 3 - 1, tap / 3 - 1), int2(0), int2(size) - 1));
        const float neighbor = viewport::surface_distance(view, size, at, scene.read(at));
        return metal::isfinite(neighbor) ? metal::max(depth - metal::fast::log2(neighbor), 0.0F) : 0.0F;
    };
    const auto average = [&](const auto... tap) { return (... + nearer(tap)) / float(sizeof...(tap)); };
    return average(0, 1, 2, 3, 5, 6, 7, 8);
}

static inline auto reflection_distance(const metal::texture2d<float, metal::access::read> pyramid,
    const shader_view_camera view,
    const shading::Ray_segment ray,
    const uint2 source,
    const float farthest,
    const float thickness,
    const float steps) -> float {
    struct March {
        float distance;
        uint mip;
        bool hit;
    };

    const uint2 size = texture_extent(pyramid);
    const uint coarsest = pyramid.get_num_mip_levels() - 1U;
    const float4 clip_start = view.projection * float4(ray.origin, 1.0F);
    const float4 clip_travel = view.projection * float4(ray.direction, 0.0F);
    const float start_depth = viewport::view_depth(view, ray.origin);
    const float depth_travel = metal::dot(ray.direction, view.forward);
    const float2 direction = (clip_travel.xy * clip_start.w - clip_start.xy * clip_travel.w) * float2(1.0F, -1.0F);
    const float2 toward = metal::select(float2(-INFINITY), float2(INFINITY), direction >= 0.0F);
    const auto march = [&](const uint, const March held) {
        const float4 clip = clip_start + held.distance * clip_travel;
        const float2 projected = shading::on_screen(clip, size).xy;
        const float2 pixel = metal::select(projected, metal::nextafter(projected, toward), direction != 0.0F);
        const auto advanced = [&] {
            const viewport::Mip_grid grid{size, held.mip};
            const uint2 cell = grid.cell(uint2(pixel));
            const uint4 bounds = grid.bounds(cell);
            const float nearest = pyramid.read(cell, held.mip).r;
            const float2 wall = shading::clip_to_ndc(float2(metal::select(bounds.xy, bounds.zw, direction > 0.0F)), float2(size));
            const float2 delta = safe_div(wall * clip.w - clip.xy, clip_travel.xy - wall * clip_travel.w, float2(INFINITY));
            const float2 forward = metal::select(float2(INFINITY), delta, direction != 0.0F && delta >= 0.0F);
            const float near_exit = clip_travel.z < 0.0F ? -clip.z / clip_travel.z : INFINITY;
            const float far_exit = clip_travel.z > clip_travel.w ? (clip.w - clip.z) / (clip_travel.z - clip_travel.w) : INFINITY;
            const float exit = metal::min(farthest, held.distance + metal::min(metal::min(forward.x, forward.y), metal::min(near_exit, far_exit)));
            const float2 path = metal::fma(float2(depth_travel), float2(held.distance, exit), float2(start_depth));
            const bool behind = metal::max(path.x, path.y) >= nearest;
            const bool hit = behind && held.mip == 0U && metal::any(cell != source) && metal::min(path.x, path.y) <= nearest + thickness;
            const float met = held.distance + safe_div(metal::clamp(path.x, nearest, nearest + thickness) - path.x, depth_travel);
            return hit                       ? March{metal::clamp(met, held.distance, exit), 0U, true}
                   : behind && held.mip > 0U ? March{held.distance, held.mip - 1U, false}
                                             : March{metal::nextafter(exit, INFINITY), metal::min(held.mip + 1U, coarsest), false};
        };
        const bool visible = clip.w > 0.0F && clip.z >= 0.0F && clip.z <= clip.w && shading::inside_extent(pixel, size);
        return visible ? advanced() : March{INFINITY, 0U, false};
    };
    const March last = fold(Steps<metal_shadow_most_steps>(2.0F * steps), March{0.0F, 0U, false}, march, [&](const March held) { return !held.hit && held.distance < farthest; });
    return present(last.distance, last.hit);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void viewport_ambient_occlusion(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const constant shader_occlusion& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const shader_view_camera view = settings.camera;
    const uint2 size = texture_extent(positions);
    const auto place = [&](const float2 pixel) { return viewport::unproject(view, size, float3(pixel, 0.5F)); };
    const auto project = [&](const float3 world) {
        const float4 projected = viewport::project(view, size, world);
        return present(projected.xy, projected.w > 0.0F);
    };
    const float4 style = settings.style;
    const metal_occlusion_parameters occlusion{
        .radius = style.x, .thickness = style.y, .power = style.z, .slices = uint(style.w), .steps = uint(settings.sampling.y), .frame = as_type<uint>(settings.sampling.x)
    };
    const float3 facing = -viewport::view_ray(view, size, shading::sample_position(p)).direction;
    output.write(float4(shading::ambient_occlusion(positions, p, safe_normalize(normals.read(p).xyz), facing, occlusion, place, project)), p);
}

[[kernel]] void viewport_occlusion_filter(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> occlusion [[texture(1)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(2)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(3)]],
    const constant float4& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const auto read = [&](const uint2 at) { return shading::Occlusion_texel{occlusion.read(at).r, normals.read(at).xyz}; };
    const metal_occlusion_filter filter{.smoothing = settings.x, .normal_power = settings.y, .stride = uint(settings.z)};
    output.write(float4(shading::filtered_occlusion(positions, p, filter, read)), p);
}

[[kernel]] void viewport_cavity_shade(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<float, metal::access::read> color [[texture(3)]],
    const constant shader_view_style& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const shader_view_camera view = settings.camera;
    const float4 style = settings.style;
    const float4 center = positions.read(p);
    const float4 base = color.read(p);
    const auto shade = [&] {
        const int2 across(int(style.z), 0);
        const float depth = viewport::view_depth(view, center.xyz);
        const float3 normal = safe_normalize(normals.read(p).xyz);
        const auto sample = [&](const int2 offset) {
            const int2 at = int2(p) + offset;
            const float4 point = clamped(positions, at);
            const float difference = depth - viewport::positive_depth(view, point);
            const auto response = [&] {
                const float bend = metal::dot(safe_normalize(clamped(normals, at).xyz) - normal, safe_normalize(point.xyz - center.xyz));
                return float2(bend, metal::max(difference, 0.0F) / style.w);
            };
            return metal::abs(difference) < style.w ? response() : float2(0.0F);
        };
        const float2 measured = sample(across) + sample(-across) + sample(across.yx) + sample(-across.yx);
        const float ridge = metal::saturate(0.5F * metal::max(measured.x, 0.0F) * style.x);
        const float valley = metal::saturate((0.5F * metal::max(-measured.x, 0.0F) + 0.25F * measured.y) * style.y);
        return float4(metal::mix(base.rgb * (1.0F - valley), float3(base.a), ridge), base.a);
    };
    output.write(center.w > 0.0F ? shade() : base, p);
}

[[kernel]] void viewport_eye_dome_shade(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::depth2d<float, metal::access::read> scene [[texture(1)]],
    const metal::texture2d<float, metal::access::read> color [[texture(2)]],
    const constant shader_view_style& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const shader_view_camera view = settings.camera;
    const float4 base = color.read(p);
    const float center = viewport::surface_distance(view, texture_extent(scene), p, scene.read(p));
    const float4 style = settings.style;
    const auto shade = [&]() {
        const float depth = metal::fast::log2(center);
        const float foreground = style.w < 1.0F || style.y == style.z ? depth_crease(scene, view, p, depth, int(style.y)) : 0.0F;
        const float surround = style.w > 0.0F && style.y != style.z ? depth_crease(scene, view, p, depth, int(style.z)) : foreground;
        const float gain = metal::fast::exp2(-style.x * metal::mix(foreground, surround, style.w));
        return float4(gain * base.rgb, base.a);
    };
    output.write(style.x > 0.0F && metal::isfinite(center) ? shade() : base, p);
}

[[kernel]] void viewport_contact_shadow(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const constant shader_contact_shadow& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float4 center = positions.read(p);
    const float3 light = settings.light.xyz;
    const float3 normal = safe_normalize(normals.read(p).xyz);
    const auto shadow = [&] {
        const shader_view_camera view = settings.camera;
        const uint2 size = texture_extent(positions);
        const float4 style = settings.style;
        const float3 start = center.xyz + normal * settings.light.w;
        const auto depth = [&](const float3 point) { return viewport::view_depth(view, point); };
        const auto project = [&](const float fraction) {
            const float3 point = start + light * (style.x * fraction);
            const float4 projected = viewport::project(view, size, point);
            return Projected{present(projected.xy, projected.w > 0.0F), depth(point)};
        };
        const packed_float2 soft(settings.fade.x, 1.0F - settings.fade.y);
        const metal_contact_parameters contact{.thickness = style.y, .growth = 1.0F, .soft = soft, .fade = 1.0F - style.z, .steps = uint(style.w)};
        return shading::contact_occlusion(size, p, contact, sample_sequence(p, settings.seed, 0U)(0U).scalar(), project, shading::position_blocker(positions, depth));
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
    const float4 style = settings.style;
    const auto marked = [&]() {
        const float2 point = shading::sample_position(p) / style.y;
        const float dotted = metal::saturate(0.5F + (style.z - metal::fast::length(point - metal::round(point))) * style.y);
        const auto edge = [&](const int2 axis) { return clamped(selected, int2(p) + axis * int(style.w)).w; };
        return part.w * metal::max(dotted, 1.0F - metal::min(metal::min(edge(int2(1, 0)), edge(int2(-1, 0))), metal::min(edge(int2(0, 1)), edge(int2(0, -1)))));
    };
    const float coverage = metal::isfinite(depth) && metal::isfinite(part_depth) && relative > style.x ? marked() : 0.0F;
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
    const auto rested = [&] {
        const float4 position = world.read(p);
        const float4 stored = previous_world.read(p);
        const bool same = position.w > 0.0F && stored.w > 0.0F && metal::distance(position.xyz, stored.xyz) < settings.tolerance;
        return same ? metal::mix(previous.read(p), present, settings.current_weight) : present;
    };
    output.write(settings.current_weight < 1.0F ? rested() : present, p);
}

[[kernel, required_threads_per_threadgroup(pyramids::tile_threads, pyramids::tile_threads, 1)]] void viewport_depth_pyramid(const pyramids::Levels levels [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(13)]],
    coherent(device) device Pyramid_scratch* const scratch [[buffer(0)]],
    const constant shader_view_camera& camera [[buffer(1)]],
    threadgroup pyramids::Tile_memory& memory [[threadgroup(0)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint2 position [[thread_position_in_threadgroup]]) {
    const pyramids::Tile<pyramids::Minimum> tile{levels, memory, position};
    const auto depth = [view = shader_view_camera(camera)](const float4 point) { return float4(viewport::positive_depth(view, point)); };
    pyramids::pyramid(tile, pyramids::texels(tile, positions, depth), texture_extent(positions), group, scratch);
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
    const float4 trace = settings.trace;
    const float4 appearance = settings.appearance;
    const uint2 size = texture_extent(positions);
    const float3 orientation = metal::cross(ground.across, ground.up);
    const float3 normal = safe_normalize(normals.read(p).xyz);
    const bool floor = surface.w > 0.0F && metal::abs(metal::dot(surface.xyz - ground.origin, orientation)) < appearance.x && metal::length_squared(normal) > 0.5F
                       && metal::abs(metal::dot(normal, orientation)) >= settings.normal_alignment;
    const float4 environment = premultiply(settings.environment);
    const auto reflected = [&]() {
        const float3 incident = viewport::view_ray(view, size, shading::sample_position(p)).direction;
        const shading::Ray_segment ray = {shading::lifted(surface.xyz, normal, appearance.y), metal::reflect(incident, normal)};
        const float distance = reflection_distance(depth_pyramid, view, ray, p, trace.x, trace.y, trace.z);
        const auto shade = [&]() {
            const float2 uv = viewport::project(view, size, ray.origin + distance * ray.direction).xy / float2(size);
            const float margin = metal::min(metal::min(uv.x, uv.y), 1.0F - metal::max(uv.x, uv.y));
            const float edge = appearance.w > 0.0F ? metal::smoothstep(0.0F, appearance.w, margin) : 1.0F;
            const float mip = metal::fast::log2(1.0F + appearance.z * distance / trace.y);
            const float4 color = color_pyramid.sample(blurred, uv, metal::level(mip));
            const float fade = settings.distance_fade_start < 1.0F ? 1.0F - metal::smoothstep(settings.distance_fade_start, 1.0F, distance / trace.x) : 1.0F;
            return metal::mix(environment, color, edge * fade);
        };
        const float4 reflection = metal::isfinite(distance) ? shade() : environment;
        const float facing = metal::saturate(-metal::dot(incident, normal));
        const float fresnel = fresnel_schlick(facing, trace.w);
        return reflection * (fresnel * surface.w);
    };
    output.write(floor ? reflected() : float4(0.0F), p);
}
