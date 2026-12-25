#include "graphics/effects/environment/volumes.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/random/sequences.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool shaded_ahead [[function_constant(0)]];

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto transport_of(constant metal_medium_parameters& medium) -> float3 { return shading::Diffusion::through(shading::medium_of(medium), shading::phase_of(medium).asymmetry()).transport; }

template <typename... Record>
inline auto lit(constant Volume_layer& layer,
    constant metal_medium_parameters& medium,
    const device metal_local_light* lights,
    const metal::texture3d<float> stored,
    const metal::texture2d<float, metal::access::read> surfaces,
    const metal::texture2d<float, metal::access::read> sunlit,
    const Ray view,
    const shading::Ray_path path,
    const metal_march_parameters march,
    const uint2 position,
    const Record... record) -> shading::Transported {
    const Volume volume{layer.density, shading::medium_of(medium)};
    const auto phase = shading::phase_of(medium);
    const float2 draws = sample_sequence(position, layer.frame, seeded(layer.density.seed))(0U).square;
    const Volume_budget budget = Volume_budget::within(layer, march.samples, shaded_ahead);
    const metal_contact_parameters contact = with<&metal_contact_parameters::steps>(metal_contact_parameters(layer.screen), budget.screen_samples);
    const Scene_shade scene{layer.view, layer.sunward, contact, layer.screen_reach, surfaces, sunlit, position, draws.y};
    const auto marched = [&](const bool through) {
        return shading::shadowing(volume, Steps<volume_most_shadow_samples>(budget.shadow_samples), layer.shadow_growth, metal::fract(draws.x + draws.y), through);
    };
    const auto shadow = [&](const uint first, const bool through) {
        return [=, read = shading::stored_shadow(volume, stored, volume.medium.extinction(), first), march = marched(through)](
                   const float3 point, const float3 toward, const float distance) { return shaded_ahead ? read(point, toward, distance) : march(point, toward, distance); };
    };
    const bool spread = march.octaves > 0U;
    const auto cut = [](const shading::Optical_depths depths, const float visible) { return shading::Optical_depths{depths.toward, depths.beyond, depths.inclination, visible}; };
    const auto lamp = [&](const float3 point, const float3 toward, const float distance) { return cut(marched(spread)(point, toward, distance), scene.passed(point, toward, distance)); };
    const auto sun = [&](const float3 point, const float3 toward, const float distance) {
        const float open = scene.sunned(point);
        return cut(shadow(0U, spread)(point, toward, distance), open > 0.0F ? open * scene.passed(point, toward, distance) : 0.0F);
    };
    const auto lamps = [&](const shading::Medium held, const shading::Segment segment) {
        return fold(Steps<volume_most_lights>(budget.lights), float3(0.0F), [&](const uint index, const float3 sum) {
            return sum + shading::local_scattering(lights[index], phase, march.octaves, view.origin, view.direction, lamp)(held, segment);
        });
    };
    const auto day = [&](const float3) { return shading::Daylight{layer.sun, layer.dome, float3(layer.density.up)}; };
    return shading::seen(volume, view, path, march, draws, shading::combined(lamps, shading::daylit(view, phase, march.octaves, day, sun, shadow(2U, true))), record...);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void volume_shading(
    metal::texture3d<float, metal::access::write> output [[texture(0)]], constant Volume_layer& layer [[buffer(0)]], constant metal_medium_parameters& medium [[buffer(3)]]) {
    const uint3 voxel = grid_index();
    const float3 size(output.get_width(), output.get_height(), output.get_depth());
    const float3 point = metal::mix(float3(layer.density.lower), float3(layer.density.upper), (float3(voxel) + 0.5F) / size);
    const auto depths = shading::shadowing(Volume{layer.density, shading::medium_of(medium)}, Steps<volume_most_shadow_samples>(layer.shadow_samples), layer.shadow_growth, 0.5F, true);
    output.write(float4(depths(point, float3(layer.sun.direction), INFINITY).means(), depths(point, float3(layer.density.up), INFINITY).means()), voxel);
}

[[kernel]] void volume_layer(metal::texture2d<float, metal::access::write> radiance [[texture(0)]],
    metal::texture2d<float, metal::access::write> transmission [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    metal::texture3d<float> stored [[texture(3), function_constant(shaded_ahead)]],
    metal::texture2d<float, metal::access::read> sunlit [[texture(4)]],
    constant Volume_layer& layer [[buffer(0)]],
    const device metal_local_light* lights [[buffer(2)]],
    constant metal_medium_parameters& medium [[buffer(3)]]) {
    const uint2 position = grid_position();
    const Ray sight = world_ray(layer.view.camera, shading::sample_position(position) - float2(layer.view.jitter));
    const auto path = Volume{layer.density, {}}.path(sight.origin, sight.direction, metal::min(shading::surface_distance(layer.view, sight, depth, position), layer.reach));
    const auto result = lit(layer, medium, lights, stored, depth, sunlit, sight, path, shading::reaching(layer.march, transport_of(medium)), position);
    radiance.write(float4(result.radiance, result.moments.x), position);
    transmission.write(float4(result.transmission, result.moments.y), position);
}

[[kernel]] void volume_froxels(metal::texture3d<float, metal::access::write> radiance [[texture(0)]],
    metal::texture3d<float, metal::access::write> transmission [[texture(1)]],
    metal::texture3d<float> stored [[texture(3), function_constant(shaded_ahead)]],
    metal::texture2d<float, metal::access::read> sunlit [[texture(4)]],
    constant Volume_layer& layer [[buffer(0)]],
    const device metal_local_light* lights [[buffer(2)]],
    constant metal_medium_parameters& medium [[buffer(3)]]) {
    const uint2 column = grid_position();
    const float2 pixel = shading::sample_position(column) * extent_of(layer.view.camera.lens) / float2(radiance.get_width(), radiance.get_height());
    const metal_march_parameters march{radiance.get_depth(), layer.march.octaves, layer.march.growth, -1.0F};
    lit(layer, medium, lights, stored, {}, sunlit, world_ray(layer.view.camera, pixel), {{0.0F, layer.reach}}, march, column, [&](const uint slice, const shading::Transported held) {
        radiance.write(float4(held.radiance, held.moments.x), uint3(column, slice));
        transmission.write(float4(held.transmission, held.moments.y), uint3(column, slice));
    });
}

[[kernel]] void volume_froxel_layer(metal::texture2d<float, metal::access::write> radiance [[texture(0)]],
    metal::texture2d<float, metal::access::write> transmission [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    metal::texture3d<float> scattered [[texture(3)]],
    metal::texture3d<float> passed [[texture(4)]],
    constant Volume_layer& layer [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 pixel = shading::sample_position(position) - float2(layer.view.jitter);
    const float distance = shading::surface_distance(layer.view, world_ray(layer.view.camera, pixel), depth, position);
    const auto result = Froxels{scattered, passed, layer.reach, layer.march.growth}(pixel / extent_of(layer.view.camera.lens), distance);
    radiance.write(float4(result.radiance, result.moments.x), position);
    transmission.write(float4(result.transmission, result.moments.y), position);
}
