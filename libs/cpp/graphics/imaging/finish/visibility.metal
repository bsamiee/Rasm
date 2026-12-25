#include <metal_stdlib>

#include "graphics/imaging/finish/reprojection.h"
#include "graphics/imaging/finish/visibility.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/visibility.h"

#pragma METAL fp math_mode(safe)

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto shaded_color(const float4 color, const float coverage, const float occlusion) -> float4 {
    const float share = metal::saturate(coverage / translucency(color.a));
    return float4(color.rgb * metal::fma(-occlusion, share, 1.0F), color.a);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void render_occlusion(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const constant Render_occlusion& settings [[buffer(0)]]) {
    const uint2 p = grid_position();
    const float4 center = positions.read(p);
    const auto shade = [&] {
        const uint2 size = texture_extent(positions);
        const Metric_camera camera = Metric_camera::from(settings.camera);
        const float3 facing = -camera.ray(size, shading::sample_position(p));
        const float3 normal = shading::facing_normal(positions, p, center.xyz, sampled_normal(normals, p, settings.has_normals != 0U), facing);
        const float depth = view_depth(camera.lens, camera.view(center.xyz));
        const float4 style = settings.style;
        const metal_occlusion_parameters occlusion{
            .radius = style.x, .thickness = style.y, .power = style.z, .slices = uint(style.w), .steps = settings.steps, .seed = settings.seed, .frame = settings.frame
        };
        const auto place = [&](const float2 pixel) { return camera.point(size, pixel, depth); };
        const auto project = [&](const float3 world) { return camera.project(size, world).point; };
        return float4(shading::ambient_occlusion(positions, p, normal, facing, occlusion, place, project), normal);
    };
    output.write(shading::covered(center) ? shade() : float4(0.0F), p);
}

[[kernel]] void filter_occlusion(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> occlusion [[texture(1)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(2)]],
    const metal::texture2d<float, metal::access::read> source [[texture(3)]],
    const constant Filter_occlusion& filter [[buffer(0)]]) {
    const uint2 p = grid_position();
    const auto read = [&](const uint2 at) {
        const float4 stored = occlusion.read(at);
        return shading::Occlusion_texel{stored.x, stored.yzw};
    };
    const float shade = shading::filtered_occlusion(positions, p, {filter.smoothing, filter.normal_power, filter.stride}, read);
    output.write(shaded_color(source.read(p), positions.read(p).w, metal::saturate(shade)), p);
}

[[kernel]] void render_shadow(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<float, metal::access::read> source [[texture(3)]],
    const constant Render_shadow& settings [[buffer(0)]]) {
    const uint2 p = grid_position();
    const float4 color = source.read(p);
    const float4 world = positions.read(p);
    const auto shade = [&] {
        const uint2 size = texture_extent(positions);
        const Metric_camera camera = Metric_camera::from(settings.camera);
        const float3 facing = -camera.ray(size, shading::sample_position(p));
        const float3 normal = shading::facing_normal(positions, p, world.xyz, sampled_normal(normals, p, settings.has_normals != 0U), facing);
        const float4 tracing = settings.tracing;
        const float3 start = camera.view(shading::lifted(world.xyz, normal, tracing.z));
        const metal_contact_parameters contact{
            .bias = metal::max(tracing.z, FLT_EPSILON * metal::length(start)), .thickness = tracing.y, .growth = 1.0F, .soft = settings.soft, .fade = settings.fade, .steps = settings.steps
        };
        const auto blocker = shading::position_blocker(positions, [&](const float3 at) { return view_depth(camera.lens, camera.view(at)); });
        const metal::float3x3 sun = shading::basis(settings.sun.xyz);
        const Steps<render_shadow_most_samples> steps(settings.samples);
        const auto sequence = sample_sequence(p, settings.frame, settings.seed, steps.count);
        const float shadows = fold(steps, 0.0F, [&](const uint index, const float held) {
            const float3 direction = sun * sequence(index).cap(1.0F - settings.sun.w);
            const float3 travel = (direction * tracing.x) * camera.axes;
            const auto project = [&](const float fraction) {
                const Projected hit = projected(camera.lens, camera.window, metal::fma(travel, float3(fraction), start));
                return Projected{present(hit.point, camera.covers(hit.depth)), hit.depth};
            };
            const float cosine = metal::dot(direction, normal);
            const float lit = metal::smoothstep(0.0F, metal::max(settings.grazing, FLT_EPSILON), cosine);
            return metal::dot(direction, settings.up.xyz) > 0.0F && cosine > 0.0F ? held + lit * shading::contact_occlusion(size, p, contact, sequence(index, 1U).scalar(), project, blocker) : held;
        });
        return shaded_color(color, world.w, tracing.w * shadows / float(steps.count));
    };
    output.write(shading::covered(world) && settings.samples > 0U ? shade() : color, p);
}
