#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <string_view>
#include <vector>

#include "graphics/effects/volumes/fire.h"
#include "graphics/effects/volumes/scene.h"
#include "graphics/scheduling/plan.h"
#include "graphics/session/session.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/primitives.h"
#include "metal/operation.hpp"

namespace effects {

using Catch::Matchers::WithinRel;

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr std::uint32_t side = 8U;
constexpr metal_medium_coefficients fog{.absorption = {.x = 0.01F, .y = 0.02F, .z = 0.1F}, .scattering = {.x = 0.04F, .y = 0.08F, .z = 0.1F}};
constexpr packed_float3 bank_corner{.x = -20, .y = -20, .z = -8};
constexpr packed_float3 bank_size{.x = 40, .y = 40, .z = 5};

struct Passed {
    double transmission;
    double light;
};

auto channel(const packed_float3& color, std::size_t index) -> double { return std::array{color.x, color.y, color.z}.at(index); }

auto bank_seen(double length, double buried, double irradiance, std::size_t index) -> Passed {
    const auto scattering = channel(fog.scattering, index);
    const auto extinction = channel(fog.absorption, index) + scattering;
    const auto passed = std::exp(-extinction * length);
    return {.transmission = passed, .light = irradiance / (4 * std::numbers::pi) * scattering / extinction * (1 - passed) * std::exp(-extinction * buried)};
}

auto looking(packed_float3 eye, packed_float2 window, std::uint32_t across, std::uint32_t down) -> shading_camera_view {
    shading_camera_view view{};
    view.camera.view_to_world = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {eye.x, eye.y, eye.z, 1}}};
    view.camera.lens = {.kind = shading_camera_projection_orthographic, .width = across, .height = down, .size = window};
    view.depth = {.scale = 1, .offset = 0, .empty = std::numeric_limits<float>::infinity(), .reciprocal = 0};
    return view;
}

auto filled(packed_float3 corner, packed_float3 size, const metal_medium_coefficients& taken) -> effect_volume {
    effect_volume volume{};
    volume.place.origin = corner;
    volume.size = size;
    volume.amount = 1;
    volume.tint = {.x = 1, .y = 1, .z = 1};
    volume.medium = {.code = metal_medium_code_coefficients, .phase = {}, .emission = {}, .coefficients = taken};
    return volume;
}

auto sun(packed_float3 toward, float irradiance) -> metal_light {
    constexpr auto radius = 0.00465F;
    const auto radiance = irradiance / (std::numbers::pi_v<float> * std::pow(std::sin(radius), 2.0F));
    metal_light lamp{};
    lamp.shape = metal_light_shape_distant;
    lamp.center = toward;
    lamp.angular_radius = radius;
    lamp.radiance = {.x = radiance, .y = radiance, .z = radiance};
    return lamp;
}

auto scene_of(const shading_camera_view& camera, std::span<const effect_volume> volumes, std::span<const metal_light> lamps) -> effect_volume_scene {
    effect_volume_scene scene{};
    scene.view.camera = camera;
    scene.view.march = {.samples = 24, .octaves = 0, .growth = 1, .cutoff = 0};
    scene.view.up = {.x = 0, .y = 1, .z = 0};
    scene.view.shadow_samples = 1;
    scene.view.shadow_growth = 1;
    scene.view.cells = 8;
    scene.view.slices = 1;
    scene.view.pixels = 1;
    scene.view.froxels.growth = 1;
    scene.volumes = volumes.data();
    scene.volume_count = static_cast<std::uint32_t>(volumes.size());
    scene.lamps = lamps.data();
    scene.lamp_count = static_cast<std::uint32_t>(lamps.size());
    return scene;
}

auto solid(const test::metal::Operation_stage& stage, MTLSize extent, MTLPixelFormat format) -> id<MTLTexture> {
    MTLTextureDescriptor* const descriptor = [[MTLTextureDescriptor alloc] init];
    descriptor.textureType = MTLTextureType3D;
    descriptor.pixelFormat = format;
    descriptor.width = extent.width;
    descriptor.height = extent.height;
    descriptor.depth = extent.depth;
    descriptor.storageMode = MTLStorageModeShared;
    descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    const id<MTLTexture> made = [stage.device newTextureWithDescriptor:descriptor];
    REQUIRE(made != nil);
    return made;
}

auto still_flame() -> effect_flame {
    effect_flame flame{};
    flame.width = 0.02F;
    flame.height = 0.06F;
    flame.root = 0.15F;
    flame.fold = 0.02F;
    flame.stretch = 1;
    flame.octaves = {.detail = 0, .roughness = 0.5F, .lacunarity = 2, .damping = 0, .advection = 0, .turn = 0};
    flame.sheet = 0.1F;
    flame.burning = 1;
    flame.temperature = 1500;
    return flame;
}

struct Burning_size {
    double volume;
    double middle;
};

auto burning_size(const effect_flame& flame) -> Burning_size {
    constexpr std::size_t nodes = 100'000;
    const auto sheet = double{flame.sheet};
    const auto top = 1 + (3 * sheet);
    const auto rows = std::views::indices(nodes) | std::views::transform([&](std::size_t at) {
        const auto rise = top * (static_cast<double>(at) + 0.5) / nodes;
        const auto under = std::max(1 - (rise / double{flame.root}), 0.0);
        const auto wide = sheet * (1 + std::tanh((1 - rise - (under * under)) / sheet)) * top / nodes;
        return std::array{wide, wide * rise};
    });
    const auto [area, moment] =
        std::ranges::fold_left(rows, std::array{0.0, 0.0}, [](const std::array<double, 2>& held, const std::array<double, 2>& row) static { return std::array{held[0] + row[0], held[1] + row[1]}; });
    const auto radius = double{flame.width} / 2;
    return {.volume = std::numbers::pi * radius * radius * double{flame.height} * area, .middle = double{flame.height} * moment / area};
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A lit bank of fog attenuates and scatters by its closed form up to the surface behind it", "[gpu][volumes]") {
    @autoreleasepool {
        struct Case {
            float surface;
            std::uint32_t samples;
            std::uint32_t near;
            bool stored;
            bool given;
            double tolerance;
        };

        const auto [surface, samples, near, stored, given, tolerance] = GENERATE(
            Case{4, 1, 0, false, false, 1e-3}, Case{6.5F, 24, 0, false, false, 1e-3}, Case{40, 24, 0, false, true, 1e-3}, Case{40, 1, 0, true, false, 5e-3}, Case{6.5F, 24, 4, true, false, 5e-3});
        CAPTURE(surface, samples, near, stored, given);
        const test::metal::Operation_stage stage{side, side};
        auto bank = filled(bank_corner, bank_size, fog);
        bank.density = {
            .picture = {.texture = nullptr, .path = nullptr, .content = field_picture_content_data, .form = field_picture_form_volume, .slot = given ? 1U : 0U},
            .place = bank.place,
            .extent = bank_size,
            .sides = {metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp},
            .scale = 2,
            .lanes = 1
        };
        const std::array volumes{bank};
        const std::array lamps{sun({.x = 0, .y = 1, .z = 0}, 2)};
        auto scene = scene_of(looking({}, {2, 2}, side, side), volumes, lamps);
        scene.view.march.samples = samples;
        scene.view.near_samples = near;
        scene.view.stored = stored ? 1U : 0U;
        const auto depth = stage.plane([surface](std::uint32_t, std::uint32_t) -> std::array<float, 4> { return {surface, 0, 0, 0}; });
        const auto half = solid(stage, MTLSizeMake(2, 2, 2), MTLPixelFormatR32Float);
        constexpr std::array halves{0.5F, 0.5F, 0.5F, 0.5F, 0.5F, 0.5F, 0.5F, 0.5F};
        [half replaceRegion:MTLRegionMake3D(0, 0, 0, 2, 2, 2) mipmapLevel:0 slice:0 withBytes:halves.data() bytesPerRow:2 * sizeof(float) bytesPerImage:4 * sizeof(float)];
        const auto seen = [&](effect_volume_role role) {
            return given ? stage.picture(effect_volume_plan, scene, role, {{.role = effect_volume_role_depth, .object = depth}, {.role = effect_volume_role_grid, .object = half}})
                         : stage.picture(effect_volume_plan, scene, role, {{.role = effect_volume_role_depth, .object = depth}});
        };
        const auto light = seen(effect_volume_role_light);
        const auto transmission = seen(effect_volume_role_transmission);
        const auto length = std::clamp(double{surface}, 3.0, 8.0) - 3;
        std::ranges::for_each(std::views::cartesian_product(std::views::indices(light.size()), std::views::indices(3UZ)), [&](const auto& place) {
            const auto [at, index] = place;
            CAPTURE(at, index);
            const auto buried = 19 + (2 * (static_cast<double>(at / side) + 0.5) / side);
            const auto expected = bank_seen(length, buried, 2, index);
            CHECK_THAT(double{transmission[at].at(index)}, WithinRel(expected.transmission, 1e-3));
            CHECK_THAT(double{light[at].at(index)}, WithinRel(expected.light, tolerance));
        });
    }
}

TEST_CASE("Froxels hold the fog up to each slice as the picture sees it", "[gpu][volumes]") {
    @autoreleasepool {
        constexpr auto slices = 5U;
        constexpr auto pixels = 4U;
        constexpr auto across = side / pixels;
        const test::metal::Operation_stage stage{side, side};
        const std::array volumes{filled(bank_corner, bank_size, fog)};
        const std::array lamps{sun({.x = 0, .y = 1, .z = 0}, 2)};
        auto scene = scene_of(looking({}, {2, 2}, side, side), volumes, lamps);
        scene.view.froxels.reach = 10;
        scene.view.slices = slices;
        scene.view.pixels = pixels;
        const auto seen = [&](effect_volume_role role) {
            const auto held = solid(stage, MTLSizeMake(across, across, slices), MTLPixelFormatRGBA32Float);
            stage.run(effect_volume_plan, scene, {.role = role, .object = held});
            std::vector<std::array<float, 4>> texels(std::size_t{across} * across * slices);
            [held getBytes:texels.data()
                  bytesPerRow:across * sizeof(texels.front())
                bytesPerImage:std::size_t{across} * across * sizeof(texels.front())
                   fromRegion:MTLRegionMake3D(0, 0, 0, across, across, slices)
                  mipmapLevel:0
                        slice:0];
            return texels;
        };
        const auto light = seen(effect_volume_role_froxel_light);
        const auto transmission = seen(effect_volume_role_froxel_transmission);
        const auto froxels = effect_volume_froxels(&scene);
        CHECK(froxels.reach == scene.view.froxels.reach);
        CHECK(froxels.growth == scene.view.froxels.growth);
        std::ranges::for_each(std::views::cartesian_product(std::views::indices(light.size()), std::views::indices(3UZ)), [&](const auto& place) {
            const auto [at, index] = place;
            CAPTURE(at, index);
            const auto slice = at / (across * across);
            const auto row = at / across % across;
            const auto length = std::clamp(2.0 * static_cast<double>(slice + 1U), 3.0, 8.0) - 3;
            const auto expected = bank_seen(length, 19 + (2 * (static_cast<double>(row) + 0.5) / across), 2, index);
            CHECK_THAT(double{transmission[at].at(index)}, WithinRel(expected.transmission, 1e-3));
            CHECK_THAT(double{light[at].at(index)}, WithinRel(expected.light, 1e-3));
        });
    }
}

TEST_CASE("A blind over the fog takes the sun out of what lies below it and leaves the rest", "[gpu][volumes]") {
    @autoreleasepool {
        constexpr test::metal::Picture_size drawn{.width = 64U, .height = 4U};
        const test::metal::Operation_stage stage{side, side};
        const std::array volumes{filled(bank_corner, bank_size, fog)};
        const std::array lamps{sun({.x = 0, .y = 1, .z = 0}, 2)};
        effect_volume_shade shade{.view = looking({}, {4, 40}, drawn.width, drawn.height), .lamp = 0U, .bias = 0};
        shade.view.camera.view_to_world = {.rows = {{1, 0, 0, 0}, {0, 0, -1, 0}, {0, 1, 0, 0}, {0, 20, -5.5F, 1}}};
        auto scene = scene_of(looking({}, {2, 2}, side, side), volumes, lamps);
        scene.shades = &shade;
        scene.shade_count = 1U;
        const auto blind =
            stage.plane(drawn, [](std::uint32_t column, std::uint32_t) static -> std::array<float, 4> { return {column < drawn.width / 2 ? 1 : std::numeric_limits<float>::infinity(), 0, 0, 0}; });
        const auto light = stage.picture(effect_volume_plan, scene, effect_volume_role_light, {{.role = effect_volume_role_shade, .object = blind}});
        std::ranges::for_each(std::views::cartesian_product(std::views::indices(light.size()), std::views::indices(3UZ)), [&](const auto& place) {
            const auto [at, index] = place;
            CAPTURE(at, index);
            const auto expected = bank_seen(5, 19 + (2 * (static_cast<double>(at / side) + 0.5) / side), 2, index);
            CHECK_THAT(double{light[at].at(index)}, WithinRel(at % side < side / 2 ? 0 : expected.light, 1e-3));
        });
    }
}

TEST_CASE("Bars across the sun cut shafts that every pixel sees alike, in steps longer than a bar", "[gpu][volumes]") {
    @autoreleasepool {
        constexpr auto bars = 8U;
        constexpr test::metal::Picture_size drawn{.width = 4U, .height = 8U * bars};
        const test::metal::Operation_stage stage{side, side};
        const std::array volumes{filled(bank_corner, bank_size, fog)};
        const std::array lamps{sun({.x = 0, .y = 1, .z = 0}, 2)};
        const light_mask window{.picture = {.handle = 1U}, .center = {.x = 0, .y = 10, .z = -5.5F}, .repeats = 0U, .across = {.x = 20, .y = 0, .z = 0}, .up = {.x = 0, .y = 0, .z = 2.5F}};
        auto scene = scene_of(looking({}, {2, 2}, side, side), volumes, lamps);
        scene.view.march.samples = 5U;
        scene.masks = &window;
        scene.mask_count = 1U;
        const auto barred = stage.plane(drawn, [](std::uint32_t, std::uint32_t row) static -> std::array<float, 4> {
            const auto passed = row * bars / drawn.height % 2U == 0U ? 1.0F : 0.0F;
            return {passed, passed, passed, 1};
        });
        const auto light = stage.picture(effect_volume_plan, scene, effect_volume_role_light, {{.role = effect_volume_role_lamp, .object = barred}});
        std::ranges::for_each(std::views::cartesian_product(std::views::indices(light.size()), std::views::indices(3UZ)), [&](const auto& place) {
            const auto [at, index] = place;
            CAPTURE(at, index);
            const auto seen = [&](std::uint32_t edge) { return bank_seen(5.0 * edge / bars, 19 + (2 * (static_cast<double>(at / side) + 0.5) / side), 2, index).light; };
            const auto expected = std::ranges::fold_left(std::views::indices(bars / 2U), 0.0, [&](double held, std::uint32_t bar) { return held + seen((2U * bar) + 1U) - seen(2U * bar); });
            CHECK_THAT(double{light[at].at(index)}, WithinRel(expected, 0.05));
        });
    }
}

TEST_CASE("A thin sheet and a deep bank of one thickness in all send the same light back", "[gpu][volumes]") {
    @autoreleasepool {
        constexpr metal_medium_coefficients smoke{.absorption = {.x = 0.1F, .y = 0.1F, .z = 0.1F}, .scattering = {.x = 0.2F, .y = 0.2F, .z = 0.2F}};
        const auto depth = GENERATE(0.05F, 5.0F);
        CAPTURE(depth);
        const test::metal::Operation_stage stage{side, side};
        std::array volumes{filled({.x = -20, .y = -20, .z = -3 - depth}, {.x = 40, .y = 40, .z = depth}, smoke)};
        volumes[0].amount = 5 / depth;
        const std::array lamps{sun({.x = 0, .y = 0, .z = 1}, 2)};
        auto scene = scene_of(looking({}, {2, 2}, side, side), volumes, lamps);
        scene.view.march.samples = 64;
        const auto light = stage.picture(effect_volume_plan, scene, effect_volume_role_light);
        const auto transmission = stage.picture(effect_volume_plan, scene, effect_volume_role_transmission);
        const auto mean = std::ranges::fold_left(light, 0.0, [](double held, const std::array<float, 4>& texel) static { return held + double{texel[1]}; }) / static_cast<double>(light.size());
        CHECK_THAT(double{transmission.front()[1]}, WithinRel(std::exp(-1.5), 1e-3));
        CHECK_THAT(mean, WithinRel(2 / (4 * std::numbers::pi) * (0.2 / 0.3) * (1 - std::exp(-3.0)) / 2, 5e-3));
    }
}

TEST_CASE("A flame gives the light its fuel gives, alone or in haze, and lights the smoke beside it by as much", "[gpu][volumes]") {
    @autoreleasepool {
        constexpr std::uint32_t pixels = 64U;
        constexpr auto window = 0.1F;
        constexpr auto energy = 1000.0F;
        constexpr auto apart = 0.5F;
        constexpr auto width = 0.02F;
        constexpr auto scattering = 0.01F;
        const auto samples = GENERATE(16U, 64U);
        const auto hazy = GENERATE(false, true);
        CAPTURE(samples, hazy);
        const auto flame = still_flame();
        const auto [burned, middle] = burning_size(flame);
        effect_volume candle{};
        candle.form = effect_volume_form_flame;
        candle.flame = flame;
        candle.tint = {.x = 1, .y = 1, .z = 1};
        candle.fire.bands[0] = {.center = 0.555F, .spread = 0.005F, .energy = energy};
        candle.fire.hottest = 2000;
        candle.fire.brightness = 1;
        const auto level = static_cast<float>(middle);
        const std::array volumes{
            candle,
            filled({.x = apart - (width / 2), .y = level - (width / 2), .z = -width / 2}, {.x = width, .y = width, .z = width}, {.absorption = {}, .scattering = {scattering, scattering, scattering}}),
            filled({.x = -5, .y = -5, .z = -5}, {.x = 10, .y = 10, .z = 10}, {.absorption = {1e-6F, 1e-6F, 1e-6F}, .scattering = {}})
        };
        const auto standing = std::span{volumes}.first(hazy ? 3U : 2U);
        const auto seen = [&](packed_float3 eye, float across) {
            auto scene = scene_of(looking(eye, {across, across}, pixels, pixels), standing, {});
            scene.view.march.samples = samples;
            scene.view.cells = 32;
            return test::metal::Operation_stage{pixels, pixels}.picture(effect_volume_plan, scene, effect_volume_role_light);
        };
        const auto burning = seen({.x = 0, .y = 0.04F, .z = 1}, window);
        const auto lit = seen({.x = apart, .y = level, .z = 1}, width / 2);
        const auto pixel = std::pow(double{window} / pixels, 2.0);
        const auto intensity = std::ranges::fold_left(burning, std::array{0.0, 0.0}, [&](const std::array<double, 2>& held, const std::array<float, 4>& texel) {
            const auto luminance = (0.2126 * double{texel[0]}) + (0.7152 * double{texel[1]}) + (0.0722 * double{texel[2]});
            return std::array{held[0] + (pixel * luminance), held[1] + (pixel * double{texel[1]})};
        });
        CHECK_THAT(intensity[0], WithinRel(683.0 * double{energy} / (4 * std::numbers::pi) * burned, 0.05));
        const auto smoke = lit[(std::size_t{pixels} * pixels / 2U) + (pixels / 2U)];
        CHECK_THAT(double{smoke[1]}, WithinRel(double{scattering} * double{width} / (4 * std::numbers::pi) * intensity[1] / std::pow(double{apart}, 2.0), 0.05));
    }
}

TEST_CASE("Candles smaller than a pixel keep the light they give up close, one or a whole bank", "[gpu][volumes]") {
    @autoreleasepool {
        const auto candles = GENERATE(1U, 24U);
        CAPTURE(candles);
        const auto given = [&](std::uint32_t count, float window, std::uint32_t pixels) {
            const auto bank = std::views::indices(count) | std::views::transform([](std::uint32_t index) static {
                effect_volume candle{};
                candle.form = effect_volume_form_flame;
                candle.place.origin = {.x = (0.08F * static_cast<float>(index % 6U)) - 0.2F, .y = 0.05F * static_cast<float>(index / 6U), .z = -0.09F * static_cast<float>(index / 6U)};
                candle.flame = still_flame();
                candle.flame.seed.seed = static_cast<std::int32_t>(index);
                candle.fire.bands[0] = {.center = 0.555F, .spread = 0.005F, .energy = 1000};
                candle.fire.hottest = 2000;
                candle.fire.brightness = 1;
                return candle;
            }) | std::ranges::to<std::vector>();
            auto scene = scene_of(looking({.x = 0, .y = 0.1F, .z = 1}, {window, window}, pixels, pixels), bank, {});
            scene.view.march.samples = 64;
            scene.view.cells = 32;
            const auto light = test::metal::Operation_stage{pixels, pixels}.picture(effect_volume_plan, scene, effect_volume_role_light);
            const auto area = std::pow(double{window} / pixels, 2.0);
            return std::ranges::fold_left(light, 0.0, [&](double held, const std::array<float, 4>& texel) { return held + (area * double{texel[1]}); });
        };
        const auto near = given(1U, 0.6F, 512U);
        REQUIRE(near > 0.0);
        CHECK_THAT(given(candles, 0.6F, 8U), WithinRel(candles * near, 0.05));
        CHECK_THAT(given(candles, 0.8F, 64U), WithinRel(candles * near, 0.05));
    }
}

TEST_CASE("A sheet of smoke keeps its matter in any number of steps, and gathers it where it turns edge-on", "[gpu][volumes]") {
    @autoreleasepool {
        constexpr std::uint32_t pixels = 64U;
        const auto samples = GENERATE(24U, 128U);
        CAPTURE(samples);
        const auto taken = [&](float sheet) {
            auto wisp = filled({.x = -0.5F, .y = -0.5F, .z = -2}, {.x = 1, .y = 1, .z = 1}, {.absorption = {0.02F, 0.02F, 0.02F}, .scattering = {}});
            wisp.variation = 1;
            wisp.noise.scale_x = 1;
            wisp.noise.scale_y = 1;
            wisp.noise.octaves = {.detail = 0, .roughness = 0.5F, .lacunarity = 2, .damping = 0, .advection = 0, .turn = 0};
            wisp.noise.dimensions = 3;
            wisp.noise.basis = metal_noise_basis_code_perlin;
            wisp.noise_cells = 64;
            wisp.layers = 1;
            wisp.sheet = sheet;
            wisp.amount = 1 / sheet;
            auto scene = scene_of(looking({}, {1, 1}, pixels, pixels), std::span{&wisp, 1UZ}, {});
            scene.view.march.samples = samples;
            return test::metal::Operation_stage{pixels, pixels}.picture(effect_volume_plan, scene, effect_volume_role_transmission)
                   | std::views::transform([](const std::array<float, 4>& texel) static { return -std::log(double{texel[1]}); })
                   | std::ranges::to<std::vector>();
        };
        const auto mean = [](const std::vector<double>& depths) static { return std::ranges::fold_left(depths, 0.0, std::plus{}) / static_cast<double>(depths.size()); };
        const auto thin = taken(0.01F);
        const auto thick = taken(0.04F);
        REQUIRE(mean(thick) > 0.0);
        CHECK_THAT(mean(thin), WithinRel(mean(thick), 0.03));
        CHECK(std::ranges::max(thin) > 3 * mean(thin));
    }
}

TEST_CASE("Froxels average over the frames of a stream and start anew at a cut", "[gpu][volumes]") {
    @autoreleasepool {
        const auto cut = GENERATE(false, true);
        CAPTURE(cut);
        test::metal::Operation_stage stage{side, side};
        stage.stream.reset(graphics_stream_create());
        const std::array volumes{filled(bank_corner, bank_size, fog)};
        const auto drawn = [&](float irradiance) {
            const std::array lamps{sun({.x = 0, .y = 1, .z = 0}, irradiance)};
            auto scene = scene_of(looking({}, {2, 2}, side, side), volumes, lamps);
            scene.view.froxels.reach = 10;
            scene.view.pixels = side;
            scene.accumulation = {
                .interval = 1,
                .half_life = 1,
                .response = 1,
                .clip = std::numeric_limits<float>::infinity(),
                .certainty = std::numeric_limits<float>::infinity(),
                .separation = 1,
                .turn = 1,
                .exposure = 1
            };
            const auto froxels = effect_volume_froxels(&scene);
            scene.previous = {.camera = scene.view.camera.camera, .reach = froxels.reach, .growth = froxels.growth};
            const auto held = solid(stage, MTLSizeMake(1, 1, 1), MTLPixelFormatRGBA32Float);
            stage.run(effect_volume_plan, scene, {.role = effect_volume_role_froxel_light, .object = held});
            std::array<float, 4> texel{};
            [held getBytes:texel.data() bytesPerRow:sizeof texel bytesPerImage:sizeof texel fromRegion:MTLRegionMake3D(0, 0, 0, 1, 1, 1) mipmapLevel:0 slice:0];
            return double{texel[1]};
        };
        const auto lit = bank_seen(5, 20, 2, 1).light;
        CHECK_THAT(drawn(2), WithinRel(lit, 2e-3));
        CHECK_THAT(drawn(2), WithinRel(lit, 2e-3));
        std::ranges::for_each(std::vector(cut ? 1U : 0U, stage.stream.get()), graphics_stream_clear);
        CHECK_THAT(drawn(0), WithinRel(cut ? 0 : lit / 2, 2e-3));
    }
}

TEST_CASE("A lamp that names a picture nobody gave is refused by its row", "[volumes]") {
    const std::array volumes{filled(bank_corner, bank_size, fog)};
    std::array lamps{sun({.x = 0, .y = 1, .z = 0}, 2), sun({.x = 0, .y = 1, .z = 0}, 2)};
    lamps[1].picture.handle = 3;
    const auto scene = scene_of(looking({}, {2, 2}, side, side), volumes, lamps);
    const scheduling_request request{.width = side, .height = side};
    scheduling_refusal refusal{};
    REQUIRE(effect_volume_plan(&scene, &request, nullptr, 0U, &refusal) == 0U);
    CHECK(std::string_view{refusal.control} == "lamps.picture");
    CHECK(refusal.row == 2U);
    CHECK(refusal.value == 3.0);
}

}
