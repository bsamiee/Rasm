#include "graphics/effects/simulation/atmosphere.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <format>
#include <iterator>
#include <limits>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "graphics/effects/simulation/simulation.hpp"

namespace {

using graphics::scheduling::buffer;
using graphics::scheduling::bytes;
using graphics::scheduling::each;
using graphics::scheduling::Failure;
using graphics::scheduling::filled;
using graphics::scheduling::Pass;
using graphics::scheduling::Range;
using graphics::scheduling::Shape;
using graphics::scheduling::target_of;
using graphics::scheduling::texture;
using graphics::scheduling::viewed;
using graphics::simulation::borrowed;
using graphics::simulation::extent;
using graphics::simulation::reported;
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

struct Fog_textures {
    id<MTLTexture> _Nullable density;
    id<MTLTexture> _Nullable depth;
    id<MTLTexture> _Nullable sunward;
    id<MTLTexture> radiance;
    id<MTLTexture> transmission;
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
        .encoding = metal_display_encoding_linear_srgb,
        .solar_radius = air.solar_radius,
        .limb_darkening = scene.solar_limb,
        .observer_radius = air.medium.planet_radius + air.altitude,
        .output_limit = std::numeric_limits<float>::max()
    };
}

auto render_atmosphere(const simulation_library& library, const atmosphere_scene& scene, const Atmosphere_textures& wanted) -> std::expected<void, Failure> {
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
        auto schedule = library.schedule();
        return schedule.run(passes).and_then([&] { return schedule.finish(); });
    });
}

// --- [FOG]

auto density_grid_extent(const Volume_density& density, std::uint32_t cells) -> MTLSize {
    const auto& [lower, upper] = std::tie(density.lower, density.upper);
    const std::array sides{upper.x - lower.x, upper.y - lower.y, upper.z - lower.z};
    const auto longest = std::ranges::max(sides);
    const auto along = [&](float side) { return std::max(static_cast<NSUInteger>(std::ceil(static_cast<float>(cells) * side / longest)), NSUInteger{1U}); };
    return {.width = along(sides[0]), .height = along(sides[1]), .depth = along(sides[2])};
}

auto fog_light_sources(const Volume_layer& layer) -> std::vector<Volume_light> {
    const auto& irradiance = layer.sun.irradiance;
    const std::array distant{Volume_light{.source = volume_source_dome, .lamp = 0U}, Volume_light{.source = volume_source_sun, .lamp = 0U}};
    const bool sun = std::max({irradiance.x, irradiance.y, irradiance.z}) > 0.0F;
    auto lights = distant | std::views::filter([&](Volume_light light) { return light.source == volume_source_dome || sun; }) | std::ranges::to<std::vector>();
    lights.append_range(std::views::indices(layer.lights) | std::views::transform([](std::uint32_t lamp) static { return Volume_light{.source = volume_source_lamp, .lamp = lamp}; }));
    return lights;
}

auto render_fog(const simulation_library& library, const atmosphere_fog& fog, std::span<const metal_local_light> lamps, const Fog_textures& held) -> std::expected<void, Failure> {
    const auto device = library.device();
    const bool precompute_shadows = fog.cells > 0U;
    const bool textured = fog.layer.density.variation != 0.0F;
    auto layer_parameters = fog.layer;
    layer_parameters.lights = static_cast<std::uint32_t>(lamps.size());
    const auto sources = fog_light_sources(layer_parameters);
    const auto lit = lamps.empty() ? bytes(metal_local_light{}) : std::as_bytes(lamps) | std::ranges::to<std::vector>();
    const Shape flat{.format = MTLPixelFormatRGBA32Float, .extent = extent(held.radiance)};
    const std::array wanted{
        requested_shape(precompute_shadows, volume(MTLPixelFormatRGBA16Float, density_grid_extent(layer_parameters.density, fog.cells))),
        requested_shape(textured, volume(MTLPixelFormatR16Float, density_grid_extent(layer_parameters.density, volume_most_cells))),
        requested_shape(sources.size() > 1U, flat),
        requested_shape(sources.size() > 2U, flat)
    };
    const auto encoded = [&](const auto& made, id<MTLBuffer> lights) {
        const auto& [shadow, noise, even, odd] = made;
        const std::array accumulation{even, odd};
        const id<MTLTexture> _Nullable density = textured ? noise : held.density;
        const auto over = [&](id<MTLTexture> _Nullable grid) {
            auto layer = layer_parameters;
            layer.density.grid.handle = grid != nil ? std::bit_cast<std::uint64_t>(grid.gpuResourceID) : 0U;
            return bytes(layer);
        };
        const auto reaching = [](id<MTLTexture> _Nullable grid) static { return filled(grid) | std::ranges::to<std::vector<id<MTLAllocation>>>(); };
        const auto layer = over(density);
        const auto shadows = static_cast<double>(layer_parameters.shadow_samples);
        std::vector passes{
            Pass{
                .kernel = {.name = "volume_density"},
                .grid = extent(noise),
                .textures = {noise},
                .arguments = {{.slot = 0U, .value = over(held.density)}},
                .reached = reaching(held.density),
                .weight = static_cast<double>(volume_most_shadow_samples)
            },
            Pass{
                .kernel = {.name = "volume_shading"},
                .grid = extent(shadow),
                .textures = {shadow},
                .arguments = {{.slot = 0U, .value = layer}, {.slot = 3U, .value = bytes(fog.medium)}},
                .reached = reaching(density),
                .weight = 4.0 * shadows
            }
        };
        passes.append_range(std::views::indices(sources.size()) | std::views::transform([&](std::size_t at) {
            const auto source = sources[at];
            const bool stored = precompute_shadows && source.source != volume_source_lamp;
            return Pass{
                .kernel = {.name = "volume_layer", .constants = {{.index = 0U, .value = static_cast<std::uint32_t>(precompute_shadows), .type = MTLDataTypeBool}}},
                .grid = extent(held.radiance),
                .textures = {at + 1U == sources.size() ? held.radiance : accumulation[at % 2U], held.transmission, held.depth, shadow, held.sunward, at == 0U ? nil : accumulation[(at - 1U) % 2U]},
                .arguments = {{.slot = 0U, .value = layer}, {.slot = 2U, .value = Range{.buffer = lights}}, {.slot = 3U, .value = bytes(fog.medium)}, {.slot = 4U, .value = bytes(source)}},
                .reached = reaching(density),
                .weight = static_cast<double>(layer_parameters.march.samples) * (1.0 + (stored ? 0.0 : 2.0 * shadows))
            };
        }));
        auto schedule = library.schedule();
        return schedule.run(passes).and_then([&] { return schedule.finish(); });
    };
    return allocate_textures(device, wanted).and_then([&](const auto& made) { return buffer(device, lit).and_then([&](id<MTLBuffer> lights) { return encoded(made, lights); }); });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto simulation_atmosphere_draw(simulation_library* library, const simulation_atmosphere* atmosphere, const simulation_error** error) noexcept -> simulation_status {
    return reported(target_of(error), [&] {
        const auto& scene = atmosphere->scene;
        const auto& lens = scene.view.camera.lens;
        const Atmosphere_textures wanted{
            .sky = borrowed<>(atmosphere->sky),
            .clouds = borrowed<>(atmosphere->clouds),
            .radiance = borrowed<>(atmosphere->radiance),
            .transmission = borrowed<>(atmosphere->transmission),
            .sunlight = borrowed<>(atmosphere->sunlight),
            .panorama = borrowed<>(atmosphere->panorama),
            .depth = borrowed<>(atmosphere->depth)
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
            .and_then([&] { return render_atmosphere(*library, scene, wanted); });
    });
}

auto simulation_fog_draw(simulation_library* library, const simulation_fog* fog, const simulation_error** error) noexcept -> simulation_status {
    return reported(target_of(error), [&] {
        const auto& layer = fog->fog.layer;
        const auto& lens = layer.view.camera.lens;
        const Fog_textures held{
            .density = borrowed<>(fog->density),
            .depth = borrowed<>(fog->depth),
            .sunward = borrowed<>(fog->sunward),
            .radiance = borrowed<>(fog->radiance),
            .transmission = borrowed<>(fog->transmission)
        };
        const auto fits = [&](id<MTLTexture> _Nullable picture) { return picture == nil || (picture.width == lens.width && picture.height == lens.height && picture.textureType == MTLTextureType2D); };
        const auto& [lower, upper] = std::tie(layer.density.lower, layer.density.upper);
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
            .and_then([&] { return render_fog(*library, fog->fog, viewed(fog->lamps, fog->lamp_count), held); });
    });
}
