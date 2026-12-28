#include "graphics/effects/viewport.h"
#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/visibility.h"
#include "graphics/viewport/view.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Mip_grid {
    uint2 base;
    uint level;

    auto extent() const -> uint2 { return metal::max(uint2(1U), base >> level); }

    auto cell(const uint2 at) const -> uint2 { return metal::min(at >> level, extent() - 1U); }

    auto bounds(const uint2 at) const -> uint4 {
        const uint2 end = at + 1U;
        return uint4(at << level, metal::select(end << level, base, end == extent()));
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto depth_crease(const metal::depth2d<float, metal::access::read> scene, const metal_depth_coding meters, const uint2 p, const float depth, const int radius) -> float {
    const auto nearer = [&](const int tap) { return metal::max(depth - meters.octaves(scene.read(edge_texels, int2(p) + radius * int2(tap % 3 - 1, tap / 3 - 1), int2(0))), 0.0F); };
    const auto average = [&](const auto... tap) { return (... + nearer(tap)) / float(sizeof...(tap)); };
    return average(0, 1, 2, 3, 5, 6, 7, 8);
}

static inline auto reflection_distance(const metal::texture2d<float, metal::access::read> pyramid,
    const viewport::View view,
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
    const float start_depth = view.distance(ray.origin);
    const float depth_travel = metal::dot(ray.direction, view.forward);
    const float2 direction = (clip_travel.xy * clip_start.w - clip_start.xy * clip_travel.w) * float2(1.0F, -1.0F);
    const float2 toward = metal::select(float2(-INFINITY), float2(INFINITY), direction >= 0.0F);
    const auto march = [&](const uint, const March held) {
        const float4 clip = clip_start + held.distance * clip_travel;
        const float2 projected = shading::on_screen(clip, size).xy;
        const float2 pixel = metal::select(projected, metal::nextafter(projected, toward), direction != 0.0F);
        const auto advanced = [&] {
            const Mip_grid grid{size, held.mip};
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
    const metal::texture2d<float, metal::access::read> lighting [[texture(3)]],
    const metal::texture2d<float, metal::access::write> bounced [[texture(4)]],
    const constant shader_occlusion& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const viewport::View view = viewport::View::from(settings.camera);
    const float3 facing = -view.ray(shading::sample_position(p)).direction;
    const auto sent = [&](const int2 texel, const float3 toward) {
        const auto lit = [&] { return metal::dot(normals.read(uint2(texel)).xyz, toward) > 0.0F ? lighting.read(uint2(texel)).rgb : float3(0.0F); };
        return metal::is_null_texture(lighting) ? float3(0.0F) : lit();
    };
    const shading::Sky_view seen = shading::sky_view(positions, p, safe_normalize(normals.read(p).xyz), facing, settings.occlusion, view, sent);
    output.write(float4(seen.occlusion, seen.open), p);
    each(Steps<1U>(uint(!metal::is_null_texture(bounced))), [&](const uint) { bounced.write(float4(seen.bounced, 1.0F), p); });
}

[[kernel]] void viewport_occlusion_filter(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> occlusion [[texture(1)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(2)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(3)]],
    const constant metal_occlusion_filter& filter [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const auto read = [&](const uint2 at) { return shading::Occlusion_texel{occlusion.read(at).r, normals.read(at).xyz}; };
    output.write(float4(shading::filtered_occlusion(positions, p, filter, read)), p);
}

[[kernel]] void viewport_cavity_shade(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<float, metal::access::read> color [[texture(3)]],
    const constant shader_cavity& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const viewport::View view = viewport::View::from(settings.camera);
    const float4 center = positions.read(p);
    const float4 base = color.read(p);
    const auto shade = [&] {
        const int2 across(settings.stride, 0);
        const float depth = view.distance(center.xyz);
        const float3 normal = safe_normalize(normals.read(p).xyz);
        const auto sample = [&](const int2 offset) {
            const int2 at = int2(p) + offset;
            const float4 point = clamped(positions, at);
            const float difference = depth - view.distance(point);
            const auto response = [&] {
                const float bend = metal::dot(safe_normalize(clamped(normals, at).xyz) - normal, safe_normalize(point.xyz - center.xyz));
                return float2(bend, metal::max(difference, 0.0F) / settings.reach);
            };
            return metal::abs(difference) < settings.reach ? response() : float2(0.0F);
        };
        const float2 measured = sample(across) + sample(-across) + sample(across.yx) + sample(-across.yx);
        const float ridge = metal::saturate(0.5F * metal::max(measured.x, 0.0F) * settings.ridge);
        const float valley = metal::saturate((0.5F * metal::max(-measured.x, 0.0F) + 0.25F * measured.y) * settings.valley);
        return float4(metal::mix(base.rgb * (1.0F - valley), float3(base.a), ridge), base.a);
    };
    output.write(center.w > 0.0F ? shade() : base, p);
}

[[kernel]] void viewport_eye_dome_shade(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::depth2d<float, metal::access::read> scene [[texture(1)]],
    const metal::texture2d<float, metal::access::read> color [[texture(2)]],
    const constant shader_eye_dome& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const metal_depth_coding meters = settings.camera.depth;
    const float4 base = color.read(p);
    const float depth = meters.octaves(scene.read(p));
    const auto shade = [&]() {
        const float foreground = settings.far_share < 1.0F || settings.near_radius == settings.far_radius ? depth_crease(scene, meters, p, depth, settings.near_radius) : 0.0F;
        const float surround = settings.far_share > 0.0F && settings.near_radius != settings.far_radius ? depth_crease(scene, meters, p, depth, settings.far_radius) : foreground;
        const float gain = metal::fast::exp2(-settings.strength * metal::mix(foreground, surround, settings.far_share));
        return float4(gain * base.rgb, base.a);
    };
    output.write(settings.strength > 0.0F && metal::isfinite(depth) ? shade() : base, p);
}

[[kernel]] void viewport_contact_shadow(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const constant shader_contact_shadow& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float4 center = positions.read(p);
    const float3 light = settings.light;
    const float3 normal = safe_normalize(normals.read(p).xyz);
    const auto shadow = [&] {
        const viewport::View view = viewport::View::from(settings.camera);
        const float3 start = center.xyz + normal * settings.normal_bias;
        const float draw = sample_sequence(p, settings.seed, 0U)(0U).scalar();
        return shading::contact_occlusion(view, texture_extent(positions), p, settings.contact, draw, start, light * settings.length, shading::position_blocker(positions, view));
    };
    output.write(float4(center.w > 0.0F && metal::dot(normal, light) > 0.0F ? shadow() : 0.0F), p);
}

[[kernel]] void viewport_occluded_ghost(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> scene [[texture(1)]],
    const metal::texture2d<float, metal::access::read> selected [[texture(2)]],
    const constant shader_occluded_ghost& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const viewport::View view = viewport::View::from(settings.camera);
    const float4 part = selected.read(p);
    const float depth = view.distance(scene.read(p));
    const float part_depth = view.distance(part);
    const float relative = (part_depth - depth) / metal::max(depth, 1e-5F);
    const float spacing = metal::max(settings.spacing, 1.0F);
    const auto marked = [&]() {
        const float2 point = shading::sample_position(p) / spacing;
        const float dotted = metal::saturate(0.5F + (settings.dot_radius - metal::fast::length(point - metal::round(point))) * spacing);
        const auto edge = [&](const int2 axis) { return clamped(selected, int2(p) + axis * int(settings.outline)).w; };
        return part.w * metal::max(dotted, 1.0F - metal::min(metal::min(edge(int2(1, 0)), edge(int2(-1, 0))), metal::min(edge(int2(0, 1)), edge(int2(0, -1)))));
    };
    const float coverage = metal::isfinite(depth) && metal::isfinite(part_depth) && relative > settings.bias ? marked() : 0.0F;
    output.write(shading::with_coverage(settings.tint, coverage), p);
}

[[kernel, required_threads_per_threadgroup(pyramid_tile_threads, pyramid_tile_threads, 1)]] void viewport_depth_pyramid(
    const metal::array<metal::texture2d<float, metal::access::write>, pyramid_level_slots> levels [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(pyramid_level_slots)]],
    coherent(device) device Pyramid_scratch* const scratch [[buffer(0)]],
    const constant metal_depth_view& camera [[buffer(1)]],
    threadgroup pyramids::Tile_memory& memory [[threadgroup(0)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint2 position [[thread_position_in_threadgroup]]) {
    const pyramids::Tile<pyramids::Reduction<pyramids::negated, pyramids::negated, true>> tile{levels, memory, position};
    const viewport::View view = viewport::View::from(camera);
    const auto depth = [&view](const float4 point) { return float4(view.distance(point)); };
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
    const viewport::View view = viewport::View::from(settings.camera);
    const viewport_plane ground = settings.plane;
    const float4 surface = positions.read(p);
    const float3 orientation = ground.normal();
    const float3 normal = safe_normalize(normals.read(p).xyz);
    const bool floor = surface.w > 0.0F && metal::abs(metal::dot(surface.xyz - float3(ground.origin), orientation)) < settings.plane_tolerance && metal::length_squared(normal) > 0.5F
                       && metal::abs(metal::dot(normal, orientation)) >= settings.normal_alignment;
    const float4 environment = premultiply(settings.environment);
    const auto reflected = [&]() {
        const float3 incident = view.ray(shading::sample_position(p)).direction;
        const shading::Ray_segment ray = {shading::lifted(surface.xyz, normal, settings.normal_bias), metal::reflect(incident, normal)};
        const float distance = reflection_distance(depth_pyramid, view, ray, p, settings.reach, settings.thickness, settings.steps);
        const auto shade = [&]() {
            const float3 met = ray.origin + distance * ray.direction;
            const float2 uv = view.pixel(met) / view.extent;
            const float margin = metal::min(metal::min(uv.x, uv.y), 1.0F - metal::max(uv.x, uv.y));
            const float edge = settings.edge_fade > 0.0F ? metal::smoothstep(0.0F, settings.edge_fade, margin) : 1.0F;
            const float lobe = 2.0F * settings.roughness * settings.roughness * distance;
            const float texel = metal::length(view.screen[0]) * metal::mix(1.0F, view.distance(met), view.spread);
            const float mip = metal::fast::log2(metal::max(lobe / texel, 1.0F));
            const float4 color = color_pyramid.sample(blurred, uv, metal::level(mip));
            const float fade = settings.distance_fade_start < 1.0F ? 1.0F - metal::smoothstep(settings.distance_fade_start, 1.0F, distance / settings.reach) : 1.0F;
            return metal::mix(environment, color, edge * fade);
        };
        const float4 reflection = metal::isfinite(distance) ? shade() : environment;
        const float facing = metal::saturate(-metal::dot(incident, normal));
        const float fresnel = fresnel_schlick(facing, settings.reflectance);
        return reflection * (fresnel * surface.w);
    };
    output.write(floor ? reflected() : float4(0.0F), p);
}
