#include <metal_stdlib>

#include "graphics/imaging/atmosphere/volumes.h"
#include "graphics/shading/geometry.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/sampling.h"
#include "graphics/shading/transport.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool shaded_ahead [[function_constant(0)]];

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

struct Sight {
    Ray ray;
    float projection;

    static auto through(const metal_camera_parameters camera, const float2 pixel) -> Sight {
        const metal::float4x4 placed = transform(camera.view_to_world);
        const Ray view = ::ray(camera.lens, window_of(camera.lens), pixel);
        return {{(placed * float4(view.origin, 1.0F)).xyz, metal::normalize((placed * float4(view.direction, 0.0F)).xyz)}, view_depth(camera.lens, view.direction)};
    }

    auto reach(const float depth, const float farthest) const -> float { return surface_depth(depth) && projection > 0.0F ? metal::min(depth / projection, farthest) : farthest; }
};

inline auto frame_draws(const uint2 position, const Volume_layer layer) -> float2 { return sample_sequence(position, layer.frame, seeded(layer.density.seed))(0U).square; }

template <typename... Record>
inline auto lit(const Volume volume,
    constant Volume_layer& layer,
    const shading::Lobed_phase phase,
    const device metal_local_light* lights,
    const metal::texture3d<float> shadows,
    const Ray view,
    const shading::Ray_path path,
    const metal_march_parameters march,
    const float2 draws,
    const Record... record) -> shading::Transported {
    const float3 extinction = volume.medium.extinction();
    const float3 share = safe_div(extinction, float3(shading::channel_mean(extinction)));
    const auto buried = [&](const float3 point, const float3 toward, const float distance, const bool through) {
        const auto depth = [&](const float3 heading, const float limit) { return volume.depth(point, heading, limit, layer.shadow_samples, layer.shadow_growth, metal::fract(draws.x + draws.y)); };
        return shading::Optical_depths{depth(toward, distance), through ? depth(-toward, INFINITY) : float3(0.0F)};
    };
    const auto shadowed = [&](const float3 point, const float3 toward, const float distance) { return buried(point, toward, distance, march.octaves > 0U); };
    const auto stored = [&](const uint first, const bool through) {
        return [=](const float3 point, const float3 toward, const float distance) {
            const auto read = [&] {
                constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
                const float4 depths = shadows.sample(linear, volume.across(point), metal::level(0.0F));
                return shading::Optical_depths{depths[first] * share, depths[first + 1U] * share};
            };
            return shaded_ahead ? read() : buried(point, toward, distance, through);
        };
    };
    const auto distant = shading::combined(shading::distant_scattering(layer.sun, phase, march.octaves, view.origin, view.direction, stored(0U, march.octaves > 0U)),
        shading::dome_scattering(layer.dome, float3(layer.density.up), phase, view.origin, view.direction, stored(2U, true)));
    const auto source = [&](const shading::Medium medium, const shading::Segment segment) {
        return fold(Steps<volume_most_lights>(layer.lights), distant(medium, segment), [&](const uint index, const float3 held) {
            return held + shading::local_scattering(lights[index], phase, march.octaves, view.origin, view.direction, shadowed)(medium, segment);
        });
    };
    const auto media = [&](const float distance, const float width) { return volume.at(view.origin + view.direction * distance, width); };
    return shading::transported(path, march, draws, media, source, record...);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void volume_shading(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    constant Volume_layer& layer [[buffer(0)]],
    constant metal_medium_parameters& medium [[buffer(3)]],
    const uint3 voxel [[thread_position_in_grid]]) {
    const float3 size(output.get_width(), output.get_height(), output.get_depth());
    const float3 point = metal::mix(float3(layer.density.lower), float3(layer.density.upper), (float3(voxel) + 0.5F) / size);
    const Volume volume{layer.density, shading::medium_of(medium)};
    const float3 up(layer.density.up);
    const float3 sun(layer.sun.direction);
    const auto depth = [&](const float3 toward) { return shading::channel_mean(volume.depth(point, toward, INFINITY, layer.shadow_samples, layer.shadow_growth, 0.5F)); };
    output.write(float4(depth(sun), depth(-sun), depth(up), depth(-up)), voxel);
}

[[kernel]] void volume_layer(metal::texture2d<float, metal::access::write> radiance [[texture(0)]],
    metal::texture2d<float, metal::access::write> transmission [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    metal::texture3d<float> shaded [[texture(3), function_constant(shaded_ahead)]],
    constant Volume_layer& layer [[buffer(0)]],
    const device metal_local_light* lights [[buffer(2)]],
    constant metal_medium_parameters& medium [[buffer(3)]]) {
    const uint2 position = grid_position();
    const Sight sight = Sight::through(layer.camera, shading::sample_position(position));
    const Volume volume{layer.density, shading::medium_of(medium)};
    const auto path = volume.inside(sight.ray.origin, sight.ray.direction, sight.reach(depth.read(position).r, layer.reach));
    const auto result = lit(volume, layer, shading::phase_of(medium), lights, shaded, sight.ray, path, layer.march, frame_draws(position, layer));
    radiance.write(float4(result.radiance, result.moments.x), position);
    transmission.write(float4(result.transmission, result.moments.y), position);
}

[[kernel]] void volume_froxels(metal::texture3d<float, metal::access::write> radiance [[texture(0)]],
    metal::texture3d<float, metal::access::write> transmission [[texture(1)]],
    metal::texture3d<float> shaded [[texture(3), function_constant(shaded_ahead)]],
    constant Volume_layer& layer [[buffer(0)]],
    const device metal_local_light* lights [[buffer(2)]],
    constant metal_medium_parameters& medium [[buffer(3)]],
    const uint2 column [[thread_position_in_grid]]) {
    const float2 pixel = shading::sample_position(column) * extent_of(layer.camera.lens) / float2(radiance.get_width(), radiance.get_height());
    const Volume volume{layer.density, shading::medium_of(medium)};
    const metal_march_parameters march{radiance.get_depth(), layer.march.octaves, layer.march.growth, -1.0F};
    const auto record = [&](const uint slice, const shading::Transported held) {
        radiance.write(float4(held.radiance, held.moments.x), uint3(column, slice));
        transmission.write(float4(held.transmission, held.moments.y), uint3(column, slice));
    };
    lit(volume, layer, shading::phase_of(medium), lights, shaded, Sight::through(layer.camera, pixel).ray, {{0.0F, layer.reach}}, march, frame_draws(column, layer), record);
}

[[kernel]] void volume_froxel_layer(metal::texture2d<float, metal::access::write> radiance [[texture(0)]],
    metal::texture2d<float, metal::access::write> transmission [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    metal::texture3d<float> scattered [[texture(3)]],
    metal::texture3d<float> passed [[texture(4)]],
    constant Volume_layer& layer [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 pixel = shading::sample_position(position);
    const float reach = Sight::through(layer.camera, pixel).reach(depth.read(position).r, layer.reach);
    const auto result = Froxels{scattered, passed, layer.reach, layer.march.growth}(pixel / extent_of(layer.camera.lens), reach);
    radiance.write(float4(result.radiance, result.moments.x), position);
    transmission.write(float4(result.transmission, result.moments.y), position);
}
