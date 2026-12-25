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
    const Volume_light light,
    const metal::texture3d<float> stored,
    const metal::texture2d<float, metal::access::read> surfaces,
    const metal::texture2d<float, metal::access::read> sunlit,
    const Ray view,
    const shading::Ray_path path,
    const metal_march_parameters march,
    const uint2 position,
    const Record... record) -> shading::Transported {
    const shading::Medium held = shading::medium_of(medium);
    const Volume volume{layer.density, with<&shading::Medium::emission>(held, light.source == volume_source_dome ? held.emission : float3(0.0F))};
    const auto phase = shading::phase_of(medium);
    const float2 draws = sample_sequence(position, layer.frame, seeded(layer.density.seed))(0U).square;
    const Scene_shade scene{layer.view, layer.sunward, metal_contact_parameters(layer.screen), layer.screen_reach, surfaces, sunlit, position, draws.y};
    const bool spread = march.octaves > 0U;
    const auto shadow = [&](const uint first, const bool through, const float3 point, const float3 toward, const float distance) {
        const bool read = shaded_ahead && light.source != volume_source_lamp;
        const Steps<volume_most_shadow_samples> steps(layer.shadow_samples);
        return read ? shading::stored_shadow(volume, stored, held.extinction(), first)(point, toward, distance)
                    : shading::shadowing(volume, steps, layer.shadow_growth, metal::fract(draws.x + draws.y), through)(point, toward, distance);
    };
    const auto cut = [&](const shading::Optical_depths depths, const float visible) { return shading::Optical_depths{depths.toward, depths.beyond, depths.inclination, visible}; };
    const auto beamed = [&](const float3 point, const float3 toward, const float distance) {
        const float open = light.source == volume_source_sun ? scene.sunned(point) : 1.0F;
        return cut(shadow(0U, spread, point, toward, distance), open > 0.0F ? open * scene.passed(point, toward, distance) : 0.0F);
    };
    const auto above = [&](const float3 point, const float3 toward, const float distance) { return shadow(2U, true, point, toward, distance); };
    const auto arriving = [&](const shading::Medium here, const shading::Segment segment) -> float3 {
        switch (light.source) {
        case volume_source_dome:
            return shading::dome_scattering(layer.dome, float3(layer.density.up), phase, view.origin, view.direction, above)(here, segment);
        case volume_source_sun:
            return shading::distant_scattering(layer.sun, phase, march.octaves, view.origin, view.direction, beamed)(here, segment);
        case volume_source_lamp:
            return shading::local_scattering(lights[light.lamp], phase, march.octaves, view.origin, view.direction, beamed)(here, segment);
        }
    };
    return shading::seen(volume, view, path, march, draws, arriving, record...);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void volume_density(metal::texture3d<float, metal::access::write> output [[texture(0)]], constant Volume_layer& layer [[buffer(0)]]) {
    const uint3 voxel = grid_index();
    const float3 cell = (float3(layer.density.upper) - float3(layer.density.lower)) / float3(output.get_width(), output.get_height(), output.get_depth());
    const float3 point = float3(layer.density.lower) + (float3(voxel) + 0.5F) * cell;
    output.write(float4(Volume{layer.density, {}}.textured(point, metal::max3(cell.x, cell.y, cell.z))), voxel);
}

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
    metal::texture2d<float, metal::access::read> gathered [[texture(5)]],
    constant Volume_layer& layer [[buffer(0)]],
    const device metal_local_light* lights [[buffer(2)]],
    constant metal_medium_parameters& medium [[buffer(3)]],
    constant Volume_light& light [[buffer(4)]]) {
    const uint2 position = grid_position();
    const Ray sight = world_ray(layer.view.camera, shading::sample_position(position) - float2(layer.view.jitter));
    const auto path = Volume{layer.density, {}}.path(sight.origin, sight.direction, metal::min(shading::surface_distance(layer.view, sight, depth, position), layer.reach));
    const auto result = lit(layer, medium, lights, light, stored, depth, sunlit, sight, path, shading::reaching(layer.march, transport_of(medium)), position);
    const float3 before = metal::is_null_texture(gathered) ? float3(0.0F) : gathered.read(position).rgb;
    radiance.write(float4(before + result.radiance, result.moments.x), position);
    transmission.write(float4(result.transmission, result.moments.y), position);
}

[[kernel]] void volume_froxels(metal::texture3d<float, metal::access::write> radiance [[texture(0)]],
    metal::texture3d<float, metal::access::write> transmission [[texture(1)]],
    metal::texture3d<float> stored [[texture(3), function_constant(shaded_ahead)]],
    metal::texture2d<float, metal::access::read> sunlit [[texture(4)]],
    metal::texture3d<float, metal::access::read> gathered [[texture(5)]],
    constant Volume_layer& layer [[buffer(0)]],
    const device metal_local_light* lights [[buffer(2)]],
    constant metal_medium_parameters& medium [[buffer(3)]],
    constant Volume_light& light [[buffer(4)]]) {
    const uint2 column = grid_position();
    const float2 pixel = shading::sample_position(column) * extent_of(layer.view.camera.lens) / float2(radiance.get_width(), radiance.get_height());
    const metal_march_parameters march{radiance.get_depth(), layer.march.octaves, layer.march.growth, -1.0F};
    lit(layer, medium, lights, light, stored, {}, sunlit, world_ray(layer.view.camera, pixel), {{0.0F, layer.reach}}, march, column, [&](const uint slice, const shading::Transported held) {
        const float3 before = metal::is_null_texture(gathered) ? float3(0.0F) : gathered.read(uint3(column, slice)).rgb;
        radiance.write(float4(before + held.radiance, held.moments.x), uint3(column, slice));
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
