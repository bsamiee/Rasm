#include "graphics/effects/simulation/atmosphere.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <format>
#include <iterator>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/effects/simulation/simulation.hpp"

namespace {

using graphics::scheduling::buffer;
using graphics::scheduling::bytes;
using graphics::scheduling::Failure;
using graphics::scheduling::Pass;
using graphics::scheduling::Range;
using graphics::scheduling::Shape;
using graphics::scheduling::texture;
using graphics::simulation::borrowed;
using graphics::simulation::extent;
using graphics::simulation::reported;
using graphics::simulation::valid;
using graphics::simulation::viewed;
using graphics::simulation::volume;
using graphics::simulation::volumes;
using graphics::simulation::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr MTLSize depth_cells{.width = 256U, .height = 96U, .depth = 1U};
constexpr MTLSize scattering_cells{.width = 48U, .height = 32U, .depth = 1U};
constexpr MTLSize radiance_cells{.width = 192U, .height = 160U, .depth = 1U};

// --- [TYPES] ---------------------------------------------------------------------------

struct Pictures {
    id<MTLTexture> _Nullable sky;
    id<MTLTexture> _Nullable clouds;
    id<MTLTexture> _Nullable radiance;
    id<MTLTexture> _Nullable transmission;
    id<MTLTexture> _Nullable sunlight;
    id<MTLTexture> _Nullable panorama;
    id<MTLTexture> _Nullable depth;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto disc(const atmosphere_scene& scene) -> shader_clear_sky {
    const auto& air = scene.air;
    const auto sine = std::sin(air.solar_radius);
    const auto area = std::numbers::pi_v<float> * sine * sine * (1.0F - scene.solar_limb / 3.0F);
    return {
        .camera = scene.view.camera,
        .sun = air.sun,
        .solar_radiance = area > 0.0F ? air.irradiance / area : simd_float3{},
        .exposure = 1.0F,
        .encoding = metal_display_encoding_linear_srgb,
        .solar_radius = air.solar_radius,
        .limb_darkening = scene.solar_limb,
        .observer_radius = air.medium.planet_radius + air.altitude,
        .output_limit = std::numeric_limits<float>::max()
    };
}

auto drawn(const simulation_library& library, const atmosphere_scene& scene, const Pictures& wanted) -> std::expected<void, Failure> {
    const auto flat = [](MTLSize cells) static { return Shape{.format = MTLPixelFormatRGBA32Float, .extent = cells}; };
    const auto cells = scene.cloudy != 0U ? scene.cells : 4U;
    const MTLSize shade{.width = cells, .height = cells / 4U, .depth = cells};
    return volumes(library.device(), std::array{flat(depth_cells), flat(scattering_cells), flat(radiance_cells), volume(MTLPixelFormatRGBA16Float, shade)}).and_then([&](const auto& made) {
        const auto& [depth, scattered, sky, shadow] = made;
        const auto stored = scene.cloudy != 0U ? shadow : nil;
        const auto& air = scene.air;
        const auto& clouds = scene.clouds;
        const auto& view = scene.view;
        const auto samples = static_cast<double>(air.samples);
        std::vector passes{
            Pass{.kernel = {.name = "atmosphere_optical_depth"}, .grid = depth_cells, .textures = {depth}, .arguments = {{.slot = 0U, .value = bytes(air.medium)}}},
            Pass{
                .kernel = {.name = "atmosphere_multiple_scattering"},
                .grid = scattering_cells,
                .textures = {scattered, depth},
                .arguments = {{.slot = 0U, .value = bytes(air.medium)}},
                .weight = samples
            },
            Pass{.kernel = {.name = "clear_sky_scattering"}, .grid = radiance_cells, .textures = {sky, depth, scattered}, .arguments = {{.slot = 0U, .value = bytes(air)}}, .weight = samples}
        };
        const auto added = [&](bool given, const Pass& pass) { passes.insert(passes.end(), given ? 1U : 0U, pass); };
        added(stored != nil,
            Pass{
                .kernel = {.name = "cloud_shading"},
                .grid = shade,
                .textures = {shadow},
                .arguments = {{.slot = 0U, .value = bytes(clouds)}, {.slot = 1U, .value = bytes(air)}},
                .weight = static_cast<double>(4U * clouds.shadow_steps)
            });
        added(wanted.sky != nil,
            Pass{
                .kernel = {.name = "clear_sky"},
                .grid = extent(wanted.sky),
                .textures = {wanted.sky, sky, nil, depth},
                .arguments = {{.slot = 0U, .value = bytes(disc(scene))}, {.slot = 1U, .value = bytes(air.medium)}}
            });
        added(wanted.panorama != nil,
            Pass{.kernel = {.name = "sky_panorama"}, .grid = extent(wanted.panorama), .textures = {wanted.panorama, sky, depth}, .arguments = {{.slot = 0U, .value = bytes(air)}}});
        added(wanted.clouds != nil && stored != nil,
            Pass{
                .kernel = {.name = "cloud_layer"},
                .grid = extent(wanted.clouds),
                .textures = {wanted.clouds, stored, depth, scattered, wanted.depth},
                .arguments = {{.slot = 0U, .value = bytes(clouds)}, {.slot = 1U, .value = bytes(air)}, {.slot = 2U, .value = bytes(view)}},
                .weight = static_cast<double>(clouds.march.samples * (clouds.near_steps + 3U))
            });
        added(wanted.radiance != nil,
            Pass{
                .kernel = {.name = "air_layer"},
                .grid = extent(wanted.radiance),
                .textures = {wanted.radiance, wanted.transmission, wanted.sunlight, wanted.depth, depth, scattered, stored},
                .arguments = {{.slot = 0U, .value = bytes(clouds)}, {.slot = 1U, .value = bytes(air)}, {.slot = 2U, .value = bytes(view)}},
                .weight = samples
            });
        auto schedule = library.schedule();
        return schedule.run(passes).and_then([&] { return schedule.finish(); });
    });
}

struct Fog_pictures {
    id<MTLTexture> _Nullable density;
    id<MTLTexture> _Nullable depth;
    id<MTLTexture> _Nullable sunward;
    id<MTLTexture> radiance;
    id<MTLTexture> transmission;
};

auto shadow_cells(const atmosphere_fog& fog) -> MTLSize {
    const auto& [lower, upper] = std::pair{fog.layer.density.lower, fog.layer.density.upper};
    const std::array sides{upper.x - lower.x, upper.y - lower.y, upper.z - lower.z};
    const auto longest = std::ranges::max(sides);
    const auto along = [&](float side) { return std::max(static_cast<NSUInteger>(std::ceil(static_cast<float>(fog.cells) * side / longest)), NSUInteger{1U}); };
    return {.width = along(sides[0]), .height = along(sides[1]), .depth = along(sides[2])};
}

auto drawn(const simulation_library& library, const atmosphere_fog& fog, std::span<const metal_local_light> lamps, const Fog_pictures& held) -> std::expected<void, Failure> {
    const auto device = library.device();
    const bool ahead = fog.cells > 0U;
    auto layer = fog.layer;
    layer.lights = static_cast<std::uint32_t>(lamps.size());
    layer.density.grid.handle = held.density != nil ? std::bit_cast<std::uint64_t>(held.density.gpuResourceID) : 0U;
    const auto lit = lamps.empty() ? bytes(metal_local_light{}) : std::as_bytes(lamps) | std::ranges::to<std::vector>();
    const auto stored = ahead ? texture(device, volume(MTLPixelFormatRGBA16Float, shadow_cells(fog))) : std::expected<id<MTLTexture>, Failure>{nil};
    return stored.and_then([&](id<MTLTexture> _Nullable shadow) {
        return buffer(device, lit).and_then([&](id<MTLBuffer> lights) {
            const auto reached = held.density != nil ? std::vector<id<MTLAllocation>>{held.density} : std::vector<id<MTLAllocation>>{};
            const auto samples = static_cast<double>(layer.march.samples);
            const auto shadows = static_cast<double>(layer.shadow_samples);
            std::vector<Pass> passes{};
            passes.insert(passes.end(),
                ahead ? 1U : 0U,
                Pass{
                    .kernel = {.name = "volume_shading"},
                    .grid = extent(shadow),
                    .textures = {shadow},
                    .arguments = {{.slot = 0U, .value = bytes(layer)}, {.slot = 3U, .value = bytes(fog.medium)}},
                    .reached = reached,
                    .weight = 4.0 * shadows
                });
            passes.push_back(Pass{
                .kernel = {.name = "volume_layer", .constants = {{.index = 0U, .value = static_cast<std::uint32_t>(ahead), .type = MTLDataTypeBool}}},
                .grid = extent(held.radiance),
                .textures = {held.radiance, held.transmission, held.depth, shadow, held.sunward},
                .arguments = {{.slot = 0U, .value = bytes(layer)}, {.slot = 2U, .value = Range{.buffer = lights}}, {.slot = 3U, .value = bytes(fog.medium)}},
                .reached = reached,
                .weight = samples * (1.0 + (2.0 * static_cast<double>(lamps.size()) + (ahead ? 0.0 : 4.0)) * shadows)
            });
            auto schedule = library.schedule();
            return schedule.run(passes).and_then([&] { return schedule.finish(); });
        });
    });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto simulation_atmosphere_draw(simulation_library* library, const simulation_atmosphere* atmosphere, const simulation_error** error) noexcept -> simulation_status {
    return reported(error, [&] {
        const auto& scene = atmosphere->scene;
        const auto& lens = scene.view.camera.lens;
        const auto image = [](void* _Nullable held) static { return borrowed<id<MTLTexture>>(held); };
        const Pictures wanted{
            .sky = image(atmosphere->sky),
            .clouds = image(atmosphere->clouds),
            .radiance = image(atmosphere->radiance),
            .transmission = image(atmosphere->transmission),
            .sunlight = image(atmosphere->sunlight),
            .panorama = image(atmosphere->panorama),
            .depth = image(atmosphere->depth)
        };
        const auto fits = [&](id<MTLTexture> _Nullable held) { return held == nil || (held.width == lens.width && held.height == lens.height && held.textureType == MTLTextureType2D); };
        const std::array layers{wanted.radiance, wanted.transmission, wanted.sunlight};
        const auto given = std::ranges::count_if(layers, [](id<MTLTexture> _Nullable held) static { return held != nil; });
        return valid({
                         {.holds = within(lens.width, atmosphere_most_side) && within(lens.height, atmosphere_most_side),
                             .reason = std::format("a picture has 1 to {} pixels a side, as its lens states", +atmosphere_most_side)},
                         {.holds = std::ranges::all_of(std::array{wanted.sky, wanted.clouds, wanted.radiance, wanted.transmission, wanted.sunlight, wanted.depth}, fits),
                             .reason = "every picture but the panorama has the pixels the lens states"},
                         {.holds = given == 0 || given == std::ssize(layers), .reason = "air over a scene goes to radiance, transmission and sunlight together"},
                         {.holds = given == 0 || wanted.depth != nil, .reason = "air over a scene needs its depth"},
                         {.holds = within(scene.air.samples, shader_sky_most_samples), .reason = std::format("a ray through the air takes 1 to {} samples", +shader_sky_most_samples)},
                         {.holds = scene.cloudy == 0U || (within(scene.cells, atmosphere_most_cells) && scene.cells >= 8U),
                             .reason = std::format("the shadow of clouds takes 8 to {} cells", +atmosphere_most_cells)},
                         {.holds = scene.cloudy == 0U || within(scene.clouds.march.samples, cloud_most_steps), .reason = std::format("a ray through clouds takes 1 to {} steps", +cloud_most_steps)},
                         {.holds = scene.cloudy == 0U || (within(scene.clouds.shadow_steps, cloud_most_shadow_steps) && within(scene.clouds.near_steps, cloud_most_near_steps)),
                             .reason = std::format("clouds take 1 to {} steps toward a light and 1 to {} near ones", +cloud_most_shadow_steps, +cloud_most_near_steps)},
                         {.holds = wanted.clouds == nil || scene.cloudy != 0U, .reason = "a picture of clouds needs clouds in the sky"},
                     })
            .and_then([&] { return drawn(*library, scene, wanted); });
    });
}

auto simulation_fog_draw(simulation_library* library, const simulation_fog* fog, const simulation_error** error) noexcept -> simulation_status {
    return reported(error, [&] {
        const auto& layer = fog->fog.layer;
        const auto& lens = layer.view.camera.lens;
        const auto image = [](void* _Nullable held) static { return borrowed<id<MTLTexture>>(held); };
        const Fog_pictures held{.density = image(fog->density), .depth = image(fog->depth), .sunward = image(fog->sunward), .radiance = image(fog->radiance), .transmission = image(fog->transmission)};
        const auto fits = [&](id<MTLTexture> _Nullable picture) { return picture == nil || (picture.width == lens.width && picture.height == lens.height && picture.textureType == MTLTextureType2D); };
        const auto& [lower, upper] = std::pair{layer.density.lower, layer.density.upper};
        return valid({
                         {.holds = within(lens.width, atmosphere_most_side) && within(lens.height, atmosphere_most_side),
                             .reason = std::format("a picture has 1 to {} pixels a side, as its lens states", +atmosphere_most_side)},
                         {.holds = held.radiance != nil && held.transmission != nil && std::ranges::all_of(std::array{held.radiance, held.transmission, held.depth}, fits),
                             .reason = "fog goes to radiance and transmission, with the pixels the lens states"},
                         {.holds = held.density == nil || held.density.textureType == MTLTextureType3D, .reason = "a density is a volume texture"},
                         {.holds = lower.x < upper.x && lower.y < upper.y && lower.z < upper.z, .reason = "the box of a fog is longer than zero on every axis"},
                         {.holds = fog->lamp_count <= volume_most_lights, .reason = std::format("fog takes at most {} lamps", +volume_most_lights)},
                         {.holds = fog->fog.cells <= atmosphere_most_cells, .reason = std::format("the shadow of a fog takes at most {} cells", +atmosphere_most_cells)},
                         {.holds = within(layer.march.samples, metal_march_most_samples) && layer.march.octaves <= metal_march_most_octaves,
                             .reason = std::format("a ray takes 1 to {} samples and at most {} octaves", +metal_march_most_samples, +metal_march_most_octaves)},
                         {.holds = within(layer.shadow_samples, volume_most_shadow_samples), .reason = std::format("a shadow takes 1 to {} samples", +volume_most_shadow_samples)},
                     })
            .and_then([&] { return drawn(*library, fog->fog, viewed(fog->lamps, fog->lamp_count), held); });
    });
}
