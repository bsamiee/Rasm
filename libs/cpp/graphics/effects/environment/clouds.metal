#include "graphics/effects/environment/clouds.h"
#include "graphics/shading/accumulation.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/random/sequences.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

[[gnu::always_inline]] auto shell_of(constant metal_cloud_layer& layer, constant shader_sky_air& air, const float pixel, const metal::texture3d<float> stored) -> Cloud_shell {
    return Cloud_shell::around(layer, air.medium.planet_radius, pixel, float(stored.get_width()));
}

[[gnu::always_inline]] auto pixel_angle(const metal_camera_parameters camera, const float2 pixel, const float3 heading) -> float {
    return metal::max(metal::length(world_ray(camera, pixel + float2(1.0F, 0.0F)).direction - heading), FLT_EPSILON);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void cloud_shading(metal::texture3d<float, metal::access::write> output [[texture(0)]], constant metal_cloud_layer& layer [[buffer(0)]], constant shader_sky_air& air [[buffer(1)]]) {
    const uint3 voxel = grid_index();
    const float3 size(output.get_width(), output.get_height(), output.get_depth());
    const Cloud_shell shell = Cloud_shell::around(layer, air.medium.planet_radius, 0.0F, size.x);
    const float3 point = shell.round(shell.grid.point((float3(voxel) + 0.5F) / size));
    const auto depths = shading::shadowing(shell, Steps<cloud_most_shadow_steps>(layer.shadow_steps), layer.shadow_growth, 0.5F, true);
    const float3 up = safe_normalize(point + float3(0.0F, shell.ground, 0.0F));
    output.write(float4(depths(point, air.sun, layer.reach).means(), depths(point, up, layer.reach).means()), voxel);
}

[[kernel]] void cloud_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture3d<float> stored [[texture(1)]],
    metal::texture2d<float> depth [[texture(2)]],
    metal::texture2d<float> scattered [[texture(3)]],
    metal::texture2d<float, metal::access::read> surfaces [[texture(4)]],
    constant metal_cloud_layer& layer [[buffer(0)]],
    constant shader_sky_air& air [[buffer(1)]],
    constant metal_depth_view& scene [[buffer(2)]]) {
    const uint2 pixel = grid_position();
    const float2 place = shading::sample_position(pixel) - float2(scene.jitter);
    const Ray view{float3(0.0F, air.altitude, 0.0F), world_ray(scene.camera, place).direction};
    const Cloud_shell shell = shell_of(layer, air, pixel_angle(scene.camera, place, view.direction), stored);
    const Cloud_shade shade{shell, stored};
    const Atmosphere atmosphere{air, depth, scattered};
    const float3 center(0.0F, shell.ground, 0.0F);
    const float3 sun = air.sun;
    const float2 size(stored.get_width(), stored.get_height());
    const shading::Lobed_phase phase{shade.droplet_phase()};
    const shading::Diffusion diffusion = shading::Diffusion::through(shell.drops, phase.asymmetry());
    const float transport = shading::channel_mean(diffusion.transport);
    const float cosine = metal::dot(view.direction, sun);
    const float2 draws = sample_sequence(pixel, layer.frame, seeded(layer.seed))(0U).square;
    const auto source = [&](const shading::Medium medium, const shading::Segment segment) {
        const float3 point = view.origin + view.direction * segment.place;
        const float3 daylight = air.irradiance * atmosphere.direct(point + center, sun);
        const float3 skylight = air.irradiance * atmosphere.diffuse(point + center, sun);
        const float4 whole = shade.at(point);
        const float beside = shell.grid.spacing(shell.flat(point), size);
        const auto toward = [&](const float along, const float width) { return shell(point + sun * along, metal::max(width, segment.place * shell.pixel)); };
        const float3 near = shading::optical_depth({{0.0F, beside}}, Steps<cloud_most_near_steps>(layer.near_steps), layer.shadow_growth, segment.draw, toward);
        const float mean_path = safe_div(1.0F, transport * shading::channel_mean(medium.extinction()), layer.cloud.turbulence);
        const float inclination = shell.facing(point, sun, metal::clamp(mean_path, layer.cloud.interface, layer.cloud.turbulence));
        const shading::Optical_depths sunward{near + shade.at(point + sun * beside).x, float3(whole.y), inclination};
        const shading::Slab open = shading::Slab::holding(diffusion, {float3(whole.z), float3(whole.w)});
        const float3 walls = daylight * shading::isotropic_phase * open.above;
        const float3 around = diffusion.redirected * segment.attenuated(diffusion.transport) * (skylight * open.above + (skylight + walls) * open.below);
        const auto beam = [&] { return shading::Slab::holding(diffusion, sunward).beam(); };
        return medium.scattering * (daylight * shading::scattered_toward(phase, diffusion, sunward, cosine, layer.march.octaves, beam, segment) + around);
    };
    const float farthest = metal::min(shading::surface_distance(scene, view, surfaces, pixel), layer.reach);
    const auto seen = shading::traced(
        shell, view, shell.path(view.origin, view.direction, farthest), Steps<cloud_most_steps>(layer.march.samples), shading::reaching(layer.march, diffusion.transport), draws, source);
    const float opacity = 1.0F - metal::powr(shading::channel_mean(seen.transmission), transport);
    const auto behind_air = [&] {
        const auto open = [&](const float3 point) { return shade.passed(point - center, sun); };
        const auto air_between = atmosphere.between(view.origin + center, view.direction, seen.distance().x, air.samples, open);
        return air_between.radiance * opacity + air_between.transmission * seen.radiance;
    };
    output.write(opacity > 0.0F ? float4(behind_air(), opacity) : float4(0.0F), pixel);
}

[[kernel]] void air_layer(metal::texture2d<float, metal::access::write> radiance [[texture(0)]],
    metal::texture2d<float, metal::access::write> transmission [[texture(1)]],
    metal::texture2d<float, metal::access::write> sunlight [[texture(2)]],
    metal::texture2d<float, metal::access::read> surfaces [[texture(3)]],
    metal::texture2d<float> depth [[texture(4)]],
    metal::texture2d<float> scattered [[texture(5)]],
    metal::texture3d<float> stored [[texture(6)]],
    constant metal_cloud_layer& layer [[buffer(0)]],
    constant shader_sky_air& air [[buffer(1)]],
    constant metal_depth_view& scene [[buffer(2)]]) {
    const uint2 pixel = grid_position();
    const Ray view{float3(0.0F, air.altitude, 0.0F), world_ray(scene.camera, shading::sample_position(pixel) - float2(scene.jitter)).direction};
    const Cloud_shell shell = shell_of(layer, air, 0.0F, stored);
    const Cloud_shade shade{shell, stored};
    const float3 center(0.0F, shell.ground, 0.0F);
    const float3 sun = air.sun;
    const Atmosphere atmosphere{air, depth, scattered};
    const float distance = shading::surface_distance(scene, view, surfaces, pixel);
    const auto open = [&](const float3 point) { return shade.passed(point - center, sun); };
    const auto seen = atmosphere.between(view.origin + center, view.direction, distance, air.samples, open);
    const auto lit = [&] {
        const float3 point = view.origin + view.direction * distance + center;
        return atmosphere.direct(point, sun) * open(point);
    };
    radiance.write(float4(seen.radiance, seen.moments.x), pixel);
    transmission.write(float4(seen.transmission, seen.moments.y), pixel);
    sunlight.write(float4(metal::isfinite(distance) ? lit() : float3(0.0F), 1.0F), pixel);
}

[[kernel]] void cloud_history(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> current [[texture(1)]],
    metal::texture2d<float> history [[texture(2)]],
    constant metal_accumulation& settings [[buffer(0)]],
    constant float2& offset [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const float2 moved = (shading::sample_position(pixel) / float2(texture_extent(current)) + offset) * float2(texture_extent(history));
    const auto agreement = [](const uint2) { return 1.0F; };
    output.write(shading::accumulated(settings, current, history, metal::texture2d<float>{}, pixel, moved, agreement).mean, pixel);
}

[[kernel]] void cloud_resolve(metal::texture2d<float, metal::access::write> output [[texture(0)]], const metal::texture2d<float, metal::access::sample> cloud [[texture(1)]]) {
    const uint2 pixel = grid_position();
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    output.write(cloud.sample(smooth, shading::sample_position(pixel) / float2(output.get_width(), output.get_height())), pixel);
}
