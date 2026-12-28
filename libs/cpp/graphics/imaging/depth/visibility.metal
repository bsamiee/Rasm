#include <metal_stdlib>

#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#include "graphics/shading/visibility.h"
#include "visibility.h"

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
        const metal_depth_view view = settings.view;
        const float3 facing = -world_ray(view.camera, shading::sample_position(p) - float2(view.jitter)).direction;
        const float3 normal = shading::facing_normal(positions, p, center.xyz, sampled_normal(normals, p, settings.has_normals != 0U), facing);
        return float4(shading::sky_view(positions, p, normal, facing, settings.occlusion, view, shading::Dark{}).occlusion, normal);
    };
    output.write(shading::covered(center) ? shade() : float4(0.0F), p);
}

[[kernel]] void filter_occlusion(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> occlusion [[texture(1)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(2)]],
    const metal::texture2d<float, metal::access::read> source [[texture(3)]],
    const constant metal_occlusion_filter& filter [[buffer(0)]]) {
    const uint2 p = grid_position();
    const auto read = [&](const uint2 at) {
        const float4 stored = occlusion.read(at);
        return shading::Occlusion_texel{stored.x, stored.yzw};
    };
    const float shade = shading::filtered_occlusion(positions, p, filter, read);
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
        const metal_depth_view view = settings.view;
        const float3 facing = -world_ray(view.camera, shading::sample_position(p) - float2(view.jitter)).direction;
        const float3 normal = shading::facing_normal(positions, p, world.xyz, sampled_normal(normals, p, settings.has_normals != 0U), facing);
        const float3 start = shading::lifted(world.xyz, normal, settings.contact.bias);
        const auto blocker = shading::position_blocker(positions, view);
        const metal::float3x3 sun = shading::basis(float3(settings.sun));
        const Steps<render_shadow_most_samples> steps(settings.samples);
        const auto sequence = sample_sequence(p, settings.frame, settings.seed, steps.count);
        const float shadows = fold(steps, 0.0F, [&](const uint index, const float held) {
            const float3 direction = sun * sequence(index).cap(1.0F - settings.sun_cosine);
            const float cosine = metal::dot(direction, normal);
            const float lit = metal::smoothstep(0.0F, metal::max(settings.grazing, FLT_EPSILON), cosine);
            const auto hidden = [&] {
                return shading::contact_occlusion<render_shadow_most_steps>(view, size, p, settings.contact, sequence(index, 1U).scalar(), start, settings.reach * direction, blocker);
            };
            return metal::dot(direction, float3(settings.up)) > 0.0F && cosine > 0.0F ? held + lit * hidden() : held;
        });
        return shaded_color(color, world.w, settings.strength * shadows / float(steps.count));
    };
    output.write(shading::covered(world) && settings.samples > 0U ? shade() : color, p);
}
