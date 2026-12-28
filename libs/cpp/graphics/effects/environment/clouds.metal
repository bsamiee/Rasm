#include "graphics/effects/environment/clouds.h"
#include "graphics/reconstruction/accumulation.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/sampling.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

[[gnu::always_inline]] auto atmospheric_view(const metal_depth_view scene, const float altitude) -> metal_depth_view {
    const auto axes = scene.camera.view_to_world;
    const metal_packed_float4x4 placed{{axes.rows[0], axes.rows[1], axes.rows[2], packed_float4(0.0F, altitude, 0.0F, 1.0F)}};
    return {{placed, scene.camera.lens}, scene.depth, scene.jitter};
}

[[gnu::always_inline]] auto pixel_footprint(const metal_camera_parameters camera, const float2 at, const uint2 size, const Ray sight) -> float2 {
    const float2 pitch = extent_of(camera.lens) / float2(size);
    const auto span = [&](const float2 offset) {
        const Ray adjacent = world_ray(camera, at + offset);
        return float2(metal::length_squared(adjacent.origin - sight.origin), metal::length_squared(adjacent.direction - sight.direction));
    };
    return metal::sqrt(metal::max(span(float2(pitch.x, 0.0F)), span(float2(0.0F, pitch.y))));
}

[[gnu::always_inline]] auto camera_position(const uint2 pixel, const uint2 size, const metal_camera_parameters camera) -> float2 {
    return shading::sample_position(pixel) * extent_of(camera.lens) / float2(size);
}

template <typename Depth>
auto surface_pixel(const uint2 pixel, const uint2 size, const Depth depth) -> uint2 {
    const uint2 extent = texture_extent(depth);
    return metal::min(uint2(shading::sample_position(pixel) * float2(extent) / float2(size)), metal::subsat(extent, uint2(1U)));
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void cloud_shading(metal::texture3d<float, metal::access::write> output [[texture(0)]], constant metal_cloud_layer& layer [[buffer(0)]], constant shader_sky_air& air [[buffer(1)]]) {
    const uint3 voxel = grid_index();
    const float3 size(output.get_width(), output.get_height(), output.get_depth());
    const Cloud_shell shell = Cloud_shell::around(layer, air.medium.planet_radius, size.x);
    const float3 point = shell.round(shell.grid.point((float3(voxel) + 0.5F) / size), shell.ground);
    const auto depths = shading::shadowing(shell, Steps<cloud_most_shadow_steps>(layer.shadow_steps), layer.shadow_growth, 0.5F, true);
    const float3 up = safe_normalize(point + float3(0.0F, shell.ground, 0.0F));
    output.write(float4(depths(point, air.sun, layer.reach).means(), depths(point, up, layer.reach).means()), voxel);
}

template <typename Depth>
[[kernel]] void clouds_drawn(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture3d<float> stored [[texture(1)]],
    metal::texture2d<float> depth [[texture(2)]],
    metal::texture2d<float> scattered [[texture(3)]],
    Depth surfaces [[texture(4)]],
    metal::texture2d<float, metal::access::write> moments [[texture(5)]],
    constant metal_cloud_layer& layer [[buffer(0)]],
    constant shader_sky_air& air [[buffer(1)]],
    constant metal_depth_view& scene [[buffer(2)]]) {
    const uint2 pixel = grid_position();
    const uint2 output_size = texture_extent(output);
    const metal_camera_parameters camera = atmospheric_view(scene, air.altitude).camera;
    const float2 place = camera_position(pixel, output_size, camera) - float2(scene.jitter);
    const Ray view = world_ray(camera, place);
    const Cloud_shell shell = Cloud_shell::around(layer, air.medium.planet_radius, float(stored.get_width()), pixel_footprint(camera, place, output_size, view));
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
        const auto direct = [&] {
            const float beside = shell.grid.spacing(shell.flat(point, shell.ground), size);
            const auto toward = [&](const float along, const float width) { return shell(point + sun * along, metal::max(width, shell.footprint(segment.place))); };
            const float3 near = shading::optical_depth({{0.0F, beside}}, Steps<cloud_most_near_steps>(layer.near_steps), layer.shadow_growth, segment.draw, toward);
            const shading::Optical_depths sunward{near + shade.at(point + sun * beside).x, float3(whole.y)};
            const auto beam = [&] {
                const float mean_path = safe_div(1.0F, transport * shading::channel_mean(medium.extinction()), layer.cloud.turbulence);
                const float inclination = shell.facing(point, sun, metal::clamp(mean_path, layer.cloud.interface, layer.cloud.turbulence));
                return shading::Slab::holding(diffusion, {sunward.toward, sunward.beyond, inclination}).beam();
            };
            return daylight * shading::scattered_toward(phase, diffusion, sunward, cosine, layer.march.octaves, beam, segment);
        };
        const shading::Slab open = shading::Slab::holding(diffusion, {float3(whole.z), float3(whole.w)});
        const float3 walls = daylight * shading::isotropic_phase * open.above;
        const float3 around = diffusion.redirected * segment.attenuated(diffusion.transport) * (skylight * open.above + (skylight + walls) * open.below);
        return medium.scattering * (around + (metal::any(daylight > 0.0F) ? direct() : float3(0.0F)));
    };
    const float farthest = metal::is_null_texture(surfaces) ? layer.reach : metal::min(shading::surface_distance(scene, view, surfaces, surface_pixel(pixel, output_size, surfaces)), layer.reach);
    const auto seen = shading::traced(
        shell, view, shell.path(view.origin, view.direction, farthest), Steps<cloud_most_steps>(layer.march.samples), shading::reaching(layer.march, diffusion.transport), draws, source);
    const float opacity = 1.0F - metal::powr(shading::channel_mean(seen.transmission), transport);
    const float2 seen_distances = opacity > 0.0F ? seen.distance() : float2(0.0F);
    const auto behind_air = [&] {
        const auto open = [&](const float3 point) { return shade.passed(point - center, sun); };
        const auto air_between = atmosphere.between(view.origin + center, view.direction, seen_distances.x, air.samples, open);
        return air_between.radiance * opacity + air_between.transmission * seen.radiance;
    };
    output.write(opacity > 0.0F ? float4(behind_air(), opacity) : float4(0.0F), pixel);
    const float spread = metal::sqrt(metal::max(metal::fma(-seen_distances.x, seen_distances.x, seen_distances.y), 0.0F));
    write_bound(moments, float4(seen_distances.x, spread, 0.0F, 0.0F), pixel);
}

template <typename Depth>
[[kernel]] void air_drawn(metal::texture2d<float, metal::access::write> radiance [[texture(0)]],
    metal::texture2d<float, metal::access::write> transmission [[texture(1)]],
    metal::texture2d<float, metal::access::write> sunlight [[texture(2)]],
    Depth surfaces [[texture(3)]],
    metal::texture2d<float> depth [[texture(4)]],
    metal::texture2d<float> scattered [[texture(5)]],
    metal::texture3d<float> stored [[texture(6)]],
    constant metal_cloud_layer& layer [[buffer(0)]],
    constant shader_sky_air& air [[buffer(1)]],
    constant metal_depth_view& scene [[buffer(2)]]) {
    const uint2 pixel = grid_position();
    const bool integrated = !metal::is_null_texture(radiance) || !metal::is_null_texture(transmission);
    const uint2 size = !metal::is_null_texture(radiance) ? texture_extent(radiance) : integrated ? texture_extent(transmission) : texture_extent(sunlight);
    const metal_camera_parameters camera = atmospheric_view(scene, air.altitude).camera;
    const Ray view = world_ray(camera, camera_position(pixel, size, camera) - float2(scene.jitter));
    const Cloud_shell shell = Cloud_shell::around(layer, air.medium.planet_radius, metal::is_null_texture(stored) ? 1.0F : float(stored.get_width()));
    const Cloud_shade shade{shell, stored};
    const float3 center(0.0F, shell.ground, 0.0F);
    const float3 sun = air.sun;
    const Atmosphere atmosphere{air, depth, scattered};
    const float distance = metal::is_null_texture(surfaces) ? INFINITY : shading::surface_distance(scene, view, surfaces, surface_pixel(pixel, size, surfaces));
    const auto open = [&](const float3 point) { return shade.passed(point - center, sun); };
    const auto seen = integrated ? atmosphere.between(view.origin + center, view.direction, distance, air.samples, open) : shading::Transported::clear();
    const auto lit = [&] {
        const float3 point = view.origin + view.direction * distance + center;
        return atmosphere.direct(point, sun) * open(point);
    };
    write_bound(radiance, float4(seen.radiance, seen.moments.x), pixel);
    write_bound(transmission, float4(seen.transmission, seen.moments.y), pixel);
    write_bound(sunlight, float4(!metal::is_null_texture(sunlight) && metal::isfinite(distance) ? lit() : float3(0.0F), 1.0F), pixel);
}

INSTANTIATE_KERNEL("cloud_layer", clouds_drawn, metal::texture2d<float, metal::access::read>);
INSTANTIATE_KERNEL("cloud_layer_depth", clouds_drawn, metal::depth2d<float, metal::access::read>);
INSTANTIATE_KERNEL("air_layer", air_drawn, metal::texture2d<float, metal::access::read>);
INSTANTIATE_KERNEL("air_layer_depth", air_drawn, metal::depth2d<float, metal::access::read>);

[[kernel]] void cloud_history(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> current [[texture(1)]],
    metal::texture2d<float> history [[texture(2)]],
    metal::texture2d<float, metal::access::read> moments [[texture(3)]],
    metal::texture2d<float, metal::access::read> previous_moments [[texture(4)]],
    constant metal_accumulation& settings [[buffer(0)]],
    constant metal_cloud_frame& frame [[buffer(1)]],
    constant metal_cloud_frame& previous [[buffer(2)]],
    constant float& ground [[buffer(3)]]) {
    const uint2 pixel = grid_position();
    const float2 observed = moments.read(pixel).xy;
    const auto reprojected = [&] {
        const auto camera = atmospheric_view(frame.view, frame.altitude).camera;
        const Ray eye = world_ray(camera, camera_position(pixel, texture_extent(current), camera) - float2(frame.view.jitter));
        const float3 point = metal::fma(eye.direction, observed.x, eye.origin);
        const float2 drift = float2(previous.travel) - float2(frame.travel);
        const float3 old = metal::any(drift != 0.0F) ? Cloud_shell::round(Cloud_shell::flat(point, ground) + float3(drift.x, 0.0F, drift.y), ground) : point;
        const auto earlier = atmospheric_view(previous.view, previous.altitude);
        const Projected projected = camera_pixel(earlier, float4(old, 1.0F));
        const auto prior = [&] {
            const float2 where = projected.point * float2(texture_extent(history)) / extent_of(earlier.camera.lens);
            const float2 at = projected.point - float2(earlier.jitter);
            const Ray before = world_ray(earlier.camera, at);
            const float travelled = metal::dot(old - before.origin, before.direction);
            const float2 span = pixel_footprint(earlier.camera, at, texture_extent(history), before);
            const float width = metal::fma(travelled, span.y, span.x);
            const auto agreement = [&](const uint2 texel) {
                const float2 stored = previous_moments.read(texel).xy;
                const float tolerance = metal::max3(observed.y + stored.y, width, FLT_MIN);
                return stored.x > 0.0F ? 1.0F - metal::smoothstep(0.5F, 1.0F, metal::abs(stored.x - travelled) / tolerance) : 0.0F;
            };
            return shading::accumulated(settings, current, history, metal::texture2d<float>{}, pixel, where, agreement).mean;
        };
        return projected.depth > 0.0F && present(projected.point) ? prior() : current.read(pixel);
    };
    output.write(observed.x > 0.0F && settings.half_life > 0.0F ? reprojected() : current.read(pixel), pixel);
}

[[kernel]] void cloud_resolve(metal::texture2d<float, metal::access::write> output [[texture(0)]], const metal::texture2d<float, metal::access::sample> cloud [[texture(1)]]) {
    const uint2 pixel = grid_position();
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    output.write(metal::is_null_texture(cloud) ? float4(0.0F) : cloud.sample(smooth, shading::sample_position(pixel) / float2(output.get_width(), output.get_height())), pixel);
}
