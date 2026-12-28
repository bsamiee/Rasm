#include <metal_raytracing>
#include <metal_stdlib>

#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#include "graphics/shading/visibility.h"
#include "view.h"
#include "visibility.h"

#pragma METAL fp math_mode(safe)

namespace {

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

inline auto shaded(const metal::texture2d<float, metal::access::read> source, const uint2 pixel, const float shade, const float coverage) -> float4 {
    const auto darkened = [&] {
        const float4 color = source.read(pixel);
        return float4(color.rgb * metal::fma(-shade, metal::saturate(coverage / association(color.a)), 1.0F), color.a);
    };
    return metal::is_null_texture(source) ? float4(shade, coverage, 0.0F, 1.0F) : darkened();
}

[[gnu::always_inline]] inline auto reflection_distance(
    const metal::texture2d<float, metal::access::read> pyramid, const viewport::View view, const Ray ray, const uint2 source, const float farthest, const float thickness, const float steps) -> float {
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

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [OCCLUSION]

[[kernel]] void viewport_occluded(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::write> open [[texture(1)]],
    const metal::texture2d<float, metal::access::write> bounced [[texture(2)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(3)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(4)]],
    const metal::texture2d<uint, metal::access::read> identities [[texture(5)]],
    const metal::texture2d<float, metal::access::read> depths [[texture(6)]],
    const metal::texture2d<float, metal::access::read> lighting [[texture(7)]],
    const constant viewport_occlusion& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const viewport::View view = viewport::View::from(settings.camera);
    const viewport::Surfaces surfaces{positions, normals, identities, depths, settings.camera.depth};
    const viewport::Surface surface = surfaces.at(pixel, view);
    const float3 normal = surface.normal;
    const auto place = surfaces.placed(view);
    const auto search = [&](const auto sent) { return shading::sky_view(place, surfaces.extent(), pixel, normal, surface.eye, settings.occlusion, view, sent); };
    const auto lit = [&] {
        return search([&](const int2 texel, const float3 toward) {
            const uint2 at = uint2(texel);
            const float3 sender = sampled_normal(normals, at);
            return metal::all(sender == 0.0F) || metal::dot(sender, toward) > 0.0F ? lighting.read(at).rgb : float3(0.0F);
        });
    };
    const bool gathers = !metal::is_null_texture(lighting) && !metal::is_null_texture(bounced);
    const shading::Sky_view seen = surface.coverage <= 0.0F ? shading::Sky_view{0.0F, float3(0.0F), float3(0.0F)} : gathers ? lit() : search(shading::Dark{});
    output.write(float4(seen.occlusion, surface.coverage > 0.0F ? normal : float3(0.0F)), pixel);
    write_bound(open, float4(seen.open, surface.coverage), pixel);
    write_bound(bounced, float4(seen.bounced, surface.coverage), pixel);
}

[[kernel]] void viewport_occlusion_filtered(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<uint, metal::access::read> identities [[texture(3)]],
    const metal::texture2d<float, metal::access::read> depths [[texture(4)]],
    const metal::texture2d<float, metal::access::read> occlusion [[texture(5)]],
    const metal::texture2d<float, metal::access::read> source [[texture(6)]],
    const constant viewport_occlusion& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const viewport::View view = viewport::View::from(settings.camera);
    const viewport::Surfaces surfaces{positions, normals, identities, depths, settings.camera.depth};
    const auto place = surfaces.placed(view);
    const auto read = [&](const uint2 at) {
        const float4 stored = occlusion.read(at);
        return shading::Occlusion_texel{stored.x, stored.yzw};
    };
    const float shade = shading::filtered_occlusion(place, pixel, settings.filter, read);
    output.write(shaded(source, pixel, metal::saturate(shade), metal::saturate(place(int2(pixel)).w)), pixel);
}

// --- [SHADOW]

[[kernel]] void viewport_shadowed(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<uint, metal::access::read> identities [[texture(3)]],
    const metal::texture2d<float, metal::access::read> depths [[texture(4)]],
    const metal::texture2d<float, metal::access::read> source [[texture(5)]],
    const constant viewport_shadow& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const viewport::View view = viewport::View::from(settings.camera);
    const viewport::Surfaces surfaces{positions, normals, identities, depths, settings.camera.depth};
    const viewport::Surface surface = surfaces.at(pixel, view);
    const auto cast = [&] {
        const float3 normal = surface.normal;
        const float3 start = shading::lifted(surface.position, normal, settings.lift);
        const float3 up(settings.up);
        const auto blocker = shading::position_blocker(surfaces.placed(view), view);
        const metal::float3x3 light = shading::basis(float3(settings.sun));
        const Steps<viewport_shadow_most_samples> steps(settings.samples);
        const auto sequence = sample_sequence(pixel, settings.frame, settings.seed, steps.count);
        const float shadows = fold(steps, 0.0F, [&](const uint index, const float held) {
            const float3 direction = light * sequence(index).cap(1.0F - settings.sun_cosine);
            const float cosine = metal::dot(direction, normal);
            const auto hidden = [&] {
                return shading::contact_occlusion(view, surfaces.extent(), pixel, metal_contact_parameters(settings.contact), sequence(index, 1U).scalar(), start, settings.reach * direction, blocker);
            };
            const bool risen = metal::all(up == 0.0F) || metal::dot(direction, up) > 0.0F;
            return risen && cosine > 0.0F ? held + metal::smoothstep(0.0F, metal::max(settings.grazing, FLT_EPSILON), cosine) * hidden() : held;
        });
        return settings.strength * safe_div(shadows, float(steps.count));
    };
    output.write(shaded(source, pixel, surface.coverage > 0.0F ? cast() : 0.0F, surface.coverage), pixel);
}

// --- [REFLECTION]

[[kernel]] void viewport_distances(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<uint, metal::access::read> identities [[texture(3)]],
    const metal::texture2d<float, metal::access::read> depths [[texture(4)]],
    const constant shading_camera_view& camera [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const viewport::View view = viewport::View::from(camera);
    const viewport::Surfaces surfaces{positions, normals, identities, depths, camera.depth};
    output.write(float4(view.distance(surfaces.placed(view)(int2(pixel)))), pixel);
}

[[kernel]] void viewport_reflected(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<uint, metal::access::read> identities [[texture(3)]],
    const metal::texture2d<float, metal::access::read> depths [[texture(4)]],
    const metal::texture2d<float, metal::access::read> depth_pyramid [[texture(5)]],
    const metal::texture2d<float, metal::access::sample> color_pyramid [[texture(6)]],
    const constant viewport_reflection& settings [[buffer(0)]]) {
    constexpr metal::sampler blurred(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear, metal::mip_filter::linear);
    const uint2 pixel = grid_position();
    const viewport::View view = viewport::View::from(settings.camera);
    const viewport_plane plane = settings.plane;
    const viewport::Surface surface = viewport::Surfaces{positions, normals, identities, depths, settings.camera.depth}.at(pixel, view);
    const float3 orientation = plane.normal();
    const bool mirrors = surface.coverage > 0.0F && metal::abs(metal::dot(surface.position - float3(plane.origin), orientation)) < settings.tolerance
                         && metal::abs(metal::dot(surface.normal, orientation)) >= settings.alignment;
    const float4 environment = premultiply(float4(settings.environment));
    const auto reflected = [&] {
        const float3 normal = surface.normal;
        const Ray ray = {shading::lifted(surface.position, normal, settings.lift), metal::reflect(-surface.eye, normal)};
        const float distance = reflection_distance(depth_pyramid, view, ray, pixel, settings.reach, settings.thickness, settings.steps);
        const auto met = [&] {
            const float3 point = ray.origin + distance * ray.direction;
            const float2 uv = view.pixel(point) / view.extent;
            const float margin = metal::min(metal::min(uv.x, uv.y), 1.0F - metal::max(uv.x, uv.y));
            const float edge = settings.edge_fade > 0.0F ? metal::smoothstep(0.0F, settings.edge_fade, margin) : 1.0F;
            const float lobe = 2.0F * settings.roughness * settings.roughness * distance;
            const float texel = view.texel(point);
            const float4 color = color_pyramid.sample(blurred, uv, metal::level(metal::log2(metal::max(lobe / texel, 1.0F))));
            const float fade = settings.distance_fade < 1.0F ? 1.0F - metal::smoothstep(settings.distance_fade, 1.0F, distance / settings.reach) : 1.0F;
            return metal::mix(environment, color, edge * fade);
        };
        const float4 mirrored = metal::isfinite(distance) ? met() : environment;
        return mirrored * (fresnel_schlick(metal::saturate(metal::dot(surface.eye, normal)), settings.reflectance) * surface.coverage);
    };
    output.write(mirrors ? reflected() : float4(0.0F), pixel);
}

// --- [EXPOSURE]

[[kernel]] void viewport_exposed(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::write> total [[texture(1)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(2)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(3)]],
    const metal::texture2d<uint, metal::access::read> identities [[texture(4)]],
    const metal::texture2d<float, metal::access::read> depths [[texture(5)]],
    const metal::texture2d<float, metal::access::read> before [[texture(6)]],
    const constant viewport_exposure& settings [[buffer(0)]],
    const metal::raytracing::instance_acceleration_structure scene [[buffer(1)]],
    constant viewport_sun* const suns [[buffer(2)]]) {
    const uint2 pixel = grid_position();
    const viewport::View view = viewport::View::from(settings.camera);
    const viewport::Surface surface = viewport::Surfaces{positions, normals, identities, depths, settings.camera.depth}.at(pixel, view);
    const float3 origin = shading::lifted(surface.position, surface.normal, settings.lift);
    const auto visible = [&](const float3 direction) {
        constexpr auto triangles = metal::raytracing::geometry_type::triangle;
        metal::raytracing::intersector<metal::raytracing::instancing> query;
        query.assume_geometry_type(settings.mask <= UCHAR_MAX ? triangles : triangles | metal::raytracing::geometry_type::curve);
        query.force_opacity(metal::raytracing::forced_opacity::opaque);
        query.accept_any_intersection(true);
        return float(query.intersect(metal::raytracing::ray(origin, direction, 0.0F, settings.reach), scene, settings.mask & UCHAR_MAX).type == metal::raytracing::intersection_type::none);
    };
    const bool built = surface.identity.cut == 0U;
    const float2 sum = built ? viewport::exposed(settings, suns, surface, pixel, before, visible) : float2(0.0F);
    const float4 texel = viewport::exposure_texel(settings, sum, surface.coverage);
    total.write(float4(sum, 0.0F, 1.0F), pixel);
    output.write(float4(present(texel.x, built), texel.yzw), pixel);
}
