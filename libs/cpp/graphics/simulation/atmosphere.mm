#include "atmosphere.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <format>
#include <limits>
#include <numbers>
#include <optional>
#include <ranges>

#include "domain.hpp"

namespace {

using data::outcomes::each;
using graphics::scheduling::bytes;
using graphics::scheduling::Failure;
using graphics::scheduling::Pass;
using graphics::scheduling::reported;
using graphics::scheduling::Schedule;
using graphics::scheduling::Shape;
using graphics::scheduling::texture;
using graphics::simulation::extent;
using graphics::simulation::valid;
using graphics::simulation::volume;
using graphics::simulation::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr MTLSize depth_cells{.width = 256U, .height = 96U, .depth = 1U};
constexpr MTLSize scattering_cells{.width = 48U, .height = 32U, .depth = 1U};
constexpr MTLSize radiance_cells{.width = 192U, .height = 160U, .depth = 1U};

// --- [TYPES] ---------------------------------------------------------------------------

struct Atmosphere_textures {
    id<MTLTexture> _Nullable sky;
    id<MTLTexture> _Nullable clouds;
    id<MTLTexture> _Nullable radiance;
    id<MTLTexture> _Nullable transmission;
    id<MTLTexture> _Nullable sunlight;
    id<MTLTexture> _Nullable panorama;
    id<MTLTexture> _Nullable depth;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto requested_shape(bool needed, const Shape& shape) -> std::optional<Shape> { return needed ? std::optional{shape} : std::nullopt; }

template <std::size_t Count>
auto allocate_textures(id<MTLDevice> device, const std::array<std::optional<Shape>, Count>& layout) -> std::expected<std::array<id<MTLTexture> _Nullable, Count>, Failure> {
    std::array<id<MTLTexture> _Nullable, Count> made{};
    auto needed = std::views::indices(Count) | std::views::filter([&](std::size_t index) { return layout[index].has_value(); });
    return each(needed, [&](std::size_t index) { return texture(device, *layout[index]).transform([&](id<MTLTexture> target) { made[index] = target; }); }).transform([&] { return made; });
}

// --- [ATMOSPHERE]

auto solar_disc(const atmosphere_scene& scene) -> shader_clear_sky {
    const auto& air = scene.air;
    const auto sine = std::sin(air.solar_radius);
    const auto area = std::numbers::pi_v<float> * sine * sine * (1.0F - scene.solar_limb / 3.0F);
    return {
        .sun = air.sun,
        .solar_radiance = area > 0.0F ? air.irradiance / area : simd_float3{},
        .camera = scene.view.camera,
        .exposure = 1.0F,
        .encoding = {},
        .solar_radius = air.solar_radius,
        .limb_darkening = scene.solar_limb,
        .observer_radius = air.medium.planet_radius + air.altitude,
        .output_limit = std::numeric_limits<float>::max()
    };
}

auto render_atmosphere(const simulation_library& library, const atmosphere_scene& scene, const Atmosphere_textures& wanted, scheduling_pace pace) -> std::expected<void, Failure> {
    const auto& air = scene.air;
    const auto& clouds = scene.clouds;
    const auto& view = scene.view;
    const auto samples = static_cast<double>(air.samples);
    constexpr std::array depth_formats{MTLPixelFormatDepth16Unorm, MTLPixelFormatDepth32Float, MTLPixelFormatDepth32Float_Stencil8};
    const bool hardware_depth = std::ranges::contains(depth_formats, wanted.depth.pixelFormat);
    const auto aerial = wanted.radiance != nil ? wanted.radiance : wanted.transmission != nil ? wanted.transmission : wanted.sunlight;
    const bool sky = wanted.sky != nil || wanted.panorama != nil;
    const bool cloudy = scene.cloudy != 0U && (wanted.clouds != nil || aerial != nil);
    const bool optics = sky || cloudy || aerial != nil;
    const MTLSize cells{.width = scene.cells, .height = scene.cells / 4U, .depth = scene.cells};
    const auto flat = [](MTLSize extent) static { return Shape{.format = MTLPixelFormatRGBA32Float, .extent = extent}; };
    const std::array layout{
        requested_shape(optics, flat(depth_cells)),
        requested_shape(optics, flat(scattering_cells)),
        requested_shape(sky, flat(radiance_cells)),
        requested_shape(cloudy, volume(MTLPixelFormatRGBA16Float, cells))
    };
    return allocate_textures(library.device(), layout).and_then([&](const auto& made) {
        const auto& [depth, scattered, radiance, shadow] = made;
        const std::array passes{
            Pass{.kernel = {.name = "atmosphere_optical_depth"}, .grid = extent(depth), .textures = {depth}, .arguments = {{.slot = 0U, .value = bytes(air.medium)}}},
            Pass{.kernel = {.name = "atmosphere_multiple_scattering"}, .grid = extent(scattered), .textures = {scattered, depth}, .arguments = {{.slot = 0U, .value = bytes(air.medium)}}},
            Pass{.kernel = {.name = "clear_sky_scattering"}, .grid = extent(radiance), .textures = {radiance, depth, scattered}, .arguments = {{.slot = 0U, .value = bytes(air)}}, .weight = samples},
            Pass{
                .kernel = {.name = "cloud_shading"},
                .grid = extent(shadow),
                .textures = {shadow},
                .arguments = {{.slot = 0U, .value = bytes(clouds)}, {.slot = 1U, .value = bytes(air)}},
                .weight = static_cast<double>(4U * clouds.shadow_steps)
            },
            Pass{
                .kernel = {.name = "clear_sky"},
                .grid = extent(wanted.sky),
                .textures = {wanted.sky, radiance, nil, depth},
                .arguments = {{.slot = 0U, .value = bytes(solar_disc(scene))}, {.slot = 1U, .value = bytes(air.medium)}}
            },
            Pass{.kernel = {.name = "sky_panorama"}, .grid = extent(wanted.panorama), .textures = {wanted.panorama, radiance, depth}, .arguments = {{.slot = 0U, .value = bytes(air)}}},
            cloudy ? Pass{
                .kernel = {.name = hardware_depth ? "cloud_layer_depth" : "cloud_layer"},
                .grid = extent(wanted.clouds),
                .textures = {wanted.clouds, shadow, depth, scattered, wanted.depth, nil},
                .arguments = {{.slot = 0U, .value = bytes(clouds)}, {.slot = 1U, .value = bytes(air)}, {.slot = 2U, .value = bytes(view)}},
                .weight = static_cast<double>(clouds.march.samples) * (static_cast<double>(clouds.near_steps) + 3.0)
            } : Pass{.kernel = {.name = "cloud_resolve"}, .grid = extent(wanted.clouds), .textures = {wanted.clouds, nil}},
            Pass{
                .kernel = {.name = hardware_depth ? "air_layer_depth" : "air_layer"},
                .grid = extent(aerial),
                .textures = {wanted.radiance, wanted.transmission, wanted.sunlight, wanted.depth, depth, scattered, shadow},
                .arguments = {{.slot = 0U, .value = bytes(clouds)}, {.slot = 1U, .value = bytes(air)}, {.slot = 2U, .value = bytes(view)}},
                .weight = samples
            }
        };
        return library.queue().submit([&](Schedule& schedule) { return schedule.run(passes); }, {.pace = pace});
    });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto simulation_atmosphere_draw(simulation_library* library, const simulation_atmosphere* atmosphere, scheduling_pace pace, void** error) noexcept -> scheduling_status {
    return reported(error, [&] {
        const auto& scene = atmosphere->scene;
        const auto& lens = scene.view.camera.lens;
        const Atmosphere_textures wanted{
            .sky = atmosphere->sky,
            .clouds = atmosphere->clouds,
            .radiance = atmosphere->radiance,
            .transmission = atmosphere->transmission,
            .sunlight = atmosphere->sunlight,
            .panorama = atmosphere->panorama,
            .depth = atmosphere->depth
        };
        const auto fits = [&](id<MTLTexture> _Nullable held) { return held == nil || (held.width == lens.width && held.height == lens.height && held.textureType == MTLTextureType2D); };
        return valid({
                         {.holds = within(lens.width, atmosphere_most_side) && within(lens.height, atmosphere_most_side),
                             .reason = std::format("a picture has 1 to {} pixels a side, as its lens states", +atmosphere_most_side)},
                         {.holds = std::ranges::all_of(std::array{wanted.sky, wanted.clouds, wanted.radiance, wanted.transmission, wanted.sunlight, wanted.depth}, fits),
                             .reason = "every picture but the panorama has the pixels the lens states"},
                         {.holds = within(scene.air.samples, shader_sky_most_samples), .reason = std::format("a ray through the air takes 1 to {} samples", +shader_sky_most_samples)},
                         {.holds = scene.cloudy == 0U || (within(scene.cells, atmosphere_most_cells) && scene.cells >= 8U),
                             .reason = std::format("the shadow of clouds takes 8 to {} cells", +atmosphere_most_cells)},
                         {.holds = scene.cloudy == 0U || within(scene.clouds.march.samples, cloud_most_steps), .reason = std::format("a ray through clouds takes 1 to {} steps", +cloud_most_steps)},
                         {.holds = scene.cloudy == 0U || (within(scene.clouds.shadow_steps, cloud_most_shadow_steps) && within(scene.clouds.near_steps, cloud_most_near_steps)),
                             .reason = std::format("clouds take 1 to {} steps toward a light and 1 to {} near ones", +cloud_most_shadow_steps, +cloud_most_near_steps)},
                     })
            .and_then([&] { return render_atmosphere(*library, scene, wanted, pace); });
    });
}
