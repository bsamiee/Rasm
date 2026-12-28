#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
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

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr std::uint32_t side = 8U;
constexpr metal_medium_coefficients fog{.absorption = {.x = 0.01F, .y = 0.02F, .z = 0.1F}, .scattering = {.x = 0.04F, .y = 0.08F, .z = 0.1F}};
constexpr packed_float3 bank_corner{.x = -20, .y = -20, .z = -8};
constexpr packed_float3 bank_size{.x = 40, .y = 40, .z = 5};

// --- [SCENES]

auto looking(packed_float3 eye, packed_float2 window, std::uint32_t across, std::uint32_t down) -> shading_camera_view {
    return {
        .camera =
            {.view_to_world = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {eye.x, eye.y, eye.z, 1}}},
                .lens = {.kind = shading_camera_projection_orthographic, .width = across, .height = down, .size = window}},
        .depth = {.scale = 1, .empty = std::numeric_limits<float>::infinity()}
    };
}

auto filled(packed_float3 corner, packed_float3 size, const metal_medium_coefficients& taken) -> effect_volume {
    return {.place = {.origin = corner}, .size = size, .amount = 1, .medium = {.code = metal_medium_code_coefficients, .coefficients = taken}, .tint = {1, 1, 1}};
}

auto candle(packed_float3 root, std::int32_t seed) -> effect_volume {
    return {
        .form = effect_volume_form_flame,
        .place = {.origin = root},
        .tint = {1, 1, 1},
        .fire = {.bands = {{.center = 0.555F, .spread = 0.005F, .energy = 1000}}, .hottest = 2000, .brightness = 1},
        .flame = {
            .seed = {.seed = seed},
            .width = 0.02F,
            .height = 0.06F,
            .root = 0.15F,
            .fold = 0.02F,
            .stretch = 1,
            .octaves = {.roughness = 0.5F, .lacunarity = 2},
            .sheet = 0.1F,
            .burning = 1,
            .temperature = 1500
        }
    };
}

auto sun_overhead(float irradiance) -> metal_light {
    constexpr auto radius = 0.00465F;
    const auto radiance = irradiance / (std::numbers::pi_v<float> * std::pow(std::sin(radius), 2.0F));
    return {.shape = metal_light_shape_distant, .center = {0, 1, 0}, .angular_radius = radius, .radiance = {radiance, radiance, radiance}};
}

auto scene_of(const shading_camera_view& camera, std::span<const effect_volume> volumes, std::span<const metal_light> lamps) -> effect_volume_scene {
    return {
        .view = {.camera = camera, .march = {.samples = 24, .growth = 1}, .up = {0, 1, 0}, .froxels = {.growth = 1}, .slices = 1, .pixels = 1, .shadow_samples = 1, .shadow_growth = 1, .cells = 8},
        .volume_count = static_cast<std::uint32_t>(volumes.size()),
        .volumes = volumes.data(),
        .lamps = lamps.data(),
        .lamp_count = static_cast<std::uint32_t>(lamps.size())
    };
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

// --- [CLOSED_FORMS]

struct Passed {
    double transmission;
    double light;
};

auto bank_seen(double length, double height, double irradiance, std::size_t index) -> Passed {
    const auto channel = [&](const packed_float3& color) { return double{std::array{color.x, color.y, color.z}.at(index)}; };
    const auto scattering = channel(fog.scattering);
    const auto extinction = channel(fog.absorption) + scattering;
    const auto passed = std::exp(-extinction * length);
    return {.transmission = passed, .light = irradiance / (4 * std::numbers::pi) * scattering / extinction * (1 - passed) * std::exp(-extinction * (20 - height))};
}

auto height_of(std::size_t row, std::uint32_t rows) -> double { return 1 - (2 * (static_cast<double>(row) + 0.5) / rows); }

auto check_colors(std::span<const std::array<float, 4>> texels, double tolerance, std::invocable<std::size_t, std::size_t> auto expected) -> void {
    std::ranges::for_each(std::views::indices(texels.size() * 3U), [&](std::size_t place) {
        const auto at = place / 3U;
        const auto index = place % 3U;
        CAPTURE(at, index);
        const double want = std::invoke(expected, at, index);
        CHECK_THAT(double{texels[at].at(index)}, WithinAbs(want, 1e-8) || WithinRel(want, tolerance));
    });
}

struct Candle_light {
    double intensity;
    double middle;
};

auto candle_light() -> Candle_light {
    constexpr std::size_t nodes = 100'000;
    constexpr double lumens_per_watt = 683;
    const auto burning = candle({}, 0);
    const auto& flame = burning.flame;
    const auto sheet = double{flame.sheet};
    const auto step = (1 + (3 * sheet)) / nodes;
    const auto rise = [&](std::size_t at) { return step * (static_cast<double>(at) + 0.5); };
    const auto area = [&](std::size_t at) {
        const auto under = std::max(1 - (rise(at) / double{flame.root}), 0.0);
        return step * sheet * (1 + std::tanh((1 - rise(at) - (under * under)) / sheet));
    };
    const auto sum = [&](auto term) { return std::ranges::fold_left(std::views::indices(nodes) | std::views::transform(term), 0.0, std::plus{}); };
    const auto whole = sum(area);
    const auto volume = std::numbers::pi * std::pow(double{flame.width} / 2, 2.0) * double{flame.height} * whole;
    return {.intensity = lumens_per_watt * double{burning.fire.bands[0].energy} * volume / (4 * std::numbers::pi), .middle = double{flame.height} * sum([&](std::size_t at) {
                return rise(at) * area(at);
            }) / whole};
}

auto luminance(const std::array<float, 4>& texel) -> double { return (0.2126 * double{texel[0]}) + (0.7152 * double{texel[1]}) + (0.0722 * double{texel[2]}); }

}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [FOG]

TEST_CASE("A lit bank of fog attenuates and scatters by its closed form up to the surface behind it", "[gpu][volumes]") {
    @autoreleasepool {
        const auto [surface, samples, near, stored, given, tolerance] = GENERATE(table<float, std::uint32_t, std::uint32_t, bool, bool, double>(
            {{4.0F, 1U, 0U, false, false, 1e-3}, {6.5F, 24U, 0U, false, false, 1e-3}, {40.0F, 24U, 0U, false, true, 1e-3}, {40.0F, 1U, 0U, true, false, 5e-3}, {6.5F, 24U, 4U, true, false, 5e-3}}));
        CAPTURE(surface, samples, near, stored, given);
        const test::metal::Operation_stage stage{side, side};
        auto bank = filled(bank_corner, bank_size, fog);
        bank.density = {
            .picture = {.content = field_picture_content_data, .form = field_picture_form_volume, .slot = given ? 1U : 0U},
            .place = bank.place,
            .extent = bank_size,
            .sides = {metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp},
            .scale = 2,
            .lanes = 1
        };
        const auto lamp = sun_overhead(2);
        auto scene = scene_of(looking({}, {2, 2}, side, side), {&bank, 1UZ}, {&lamp, 1UZ});
        scene.view.march.samples = samples;
        scene.view.near_samples = near;
        scene.view.stored = stored ? 1U : 0U;
        const auto half = solid(stage, MTLSizeMake(2, 2, 2), MTLPixelFormatR32Float);
        constexpr std::array halves{0.5F, 0.5F, 0.5F, 0.5F, 0.5F, 0.5F, 0.5F, 0.5F};
        [half replaceRegion:MTLRegionMake3D(0, 0, 0, 2, 2, 2) mipmapLevel:0 slice:0 withBytes:halves.data() bytesPerRow:2 * sizeof(float) bytesPerImage:4 * sizeof(float)];
        const auto depth = stage.plane([surface](std::uint32_t, std::uint32_t) -> std::array<float, 4> { return {surface, 0, 0, 0}; });
        const auto seen = [&](effect_volume_role role) {
            return stage.picture(effect_volume_plan, scene, role, {{.role = effect_volume_role_depth, .object = depth}, {.role = effect_volume_role_grid, .object = half}});
        };
        const auto expected = [&](std::size_t at, std::size_t index) { return bank_seen(std::min(double{surface}, 8.0) - 3, height_of(at / side, side), 2, index); };
        check_colors(seen(effect_volume_role_transmission), 1e-3, [&](std::size_t at, std::size_t index) { return expected(at, index).transmission; });
        check_colors(seen(effect_volume_role_light), tolerance, [&](std::size_t at, std::size_t index) { return expected(at, index).light; });
    }
}

TEST_CASE("Froxels hold the fog up to each slice, average over the frames of a stream and start anew at a cut", "[gpu][volumes]") {
    @autoreleasepool {
        constexpr auto slices = 5U;
        constexpr auto pixels = 4U;
        constexpr auto across = side / pixels;
        const auto cut = GENERATE(false, true);
        CAPTURE(cut);
        test::metal::Operation_stage stage{side, side};
        stage.stream.reset(graphics_stream_create());
        const auto bank = filled(bank_corner, bank_size, fog);
        const auto drawn = [&](float irradiance) {
            const auto lamp = sun_overhead(irradiance);
            auto scene = scene_of(looking({}, {2, 2}, side, side), {&bank, 1UZ}, {&lamp, 1UZ});
            scene.view.froxels.reach = 10;
            scene.view.slices = slices;
            scene.view.pixels = pixels;
            constexpr auto unbounded = std::numeric_limits<float>::infinity();
            scene.accumulation = {.interval = 1, .half_life = 1, .response = 1, .clip = unbounded, .certainty = unbounded, .separation = 1, .turn = 1, .exposure = 1};
            const auto froxels = effect_volume_froxels(&scene);
            scene.previous = {.camera = scene.view.camera.camera, .reach = froxels.reach, .growth = froxels.growth};
            const auto held = solid(stage, MTLSizeMake(across, across, slices), MTLPixelFormatRGBA32Float);
            stage.run(effect_volume_plan, scene, {.role = effect_volume_role_froxel_light, .object = held});
            std::vector<std::array<float, 4>> texels(std::size_t{across} * across * slices);
            [held getBytes:texels.data()
                  bytesPerRow:across * sizeof(texels.front())
                bytesPerImage:std::size_t{across} * across * sizeof(texels.front())
                   fromRegion:MTLRegionMake3D(0, 0, 0, across, across, slices)
                  mipmapLevel:0
                        slice:0];
            return texels;
        };
        const auto lit_for = [&](double irradiance) {
            return [=](std::size_t at, std::size_t index) {
                const auto farthest = 2.0 * static_cast<double>((at / (across * across)) + 1U);
                return bank_seen(std::clamp(farthest, 3.0, 8.0) - 3, height_of(at / across % across, across), irradiance, index).light;
            };
        };
        check_colors(drawn(2), 2e-3, lit_for(2));
        check_colors(drawn(2), 2e-3, lit_for(2));
        std::ranges::for_each(std::vector(cut ? 1U : 0U, stage.stream.get()), graphics_stream_clear);
        check_colors(drawn(0), 2e-3, lit_for(cut ? 0 : 1));
    }
}

TEST_CASE("A blind over the fog takes the sun out of what lies below it and leaves the rest", "[gpu][volumes]") {
    @autoreleasepool {
        constexpr test::metal::Picture_size drawn{.width = 64U, .height = 4U};
        const test::metal::Operation_stage stage{side, side};
        const auto bank = filled(bank_corner, bank_size, fog);
        const auto lamp = sun_overhead(2);
        effect_volume_shade shade{.view = looking({}, {4, 40}, drawn.width, drawn.height)};
        shade.view.camera.view_to_world = {.rows = {{1, 0, 0, 0}, {0, 0, -1, 0}, {0, 1, 0, 0}, {0, 20, -5.5F, 1}}};
        auto scene = scene_of(looking({}, {2, 2}, side, side), {&bank, 1UZ}, {&lamp, 1UZ});
        scene.shades = &shade;
        scene.shade_count = 1U;
        const auto blind =
            stage.plane(drawn, [](std::uint32_t column, std::uint32_t) static -> std::array<float, 4> { return {column < drawn.width / 2 ? 1 : std::numeric_limits<float>::infinity(), 0, 0, 0}; });
        check_colors(stage.picture(effect_volume_plan, scene, effect_volume_role_light, {{.role = effect_volume_role_shade, .object = blind}}), 1e-3, [](std::size_t at, std::size_t index) static {
            return at % side < side / 2 ? 0 : bank_seen(5, height_of(at / side, side), 2, index).light;
        });
    }
}

TEST_CASE("Bars across the sun cut shafts that every pixel sees alike, in steps longer than a bar", "[gpu][volumes]") {
    @autoreleasepool {
        constexpr auto bars = 8U;
        constexpr test::metal::Picture_size drawn{.width = 4U, .height = 8U * bars};
        const test::metal::Operation_stage stage{side, side};
        const auto bank = filled(bank_corner, bank_size, fog);
        const auto lamp = sun_overhead(2);
        const light_mask window{.picture = {.handle = 1U}, .center = {0, 10, -5.5F}, .across = {20, 0, 0}, .up = {0, 0, 2.5F}};
        auto scene = scene_of(looking({}, {2, 2}, side, side), {&bank, 1UZ}, {&lamp, 1UZ});
        scene.view.march.samples = 5U;
        scene.masks = &window;
        scene.mask_count = 1U;
        const auto barred = stage.plane(drawn, [](std::uint32_t, std::uint32_t row) static -> std::array<float, 4> {
            const auto passed = row * bars / drawn.height % 2U == 0U ? 1.0F : 0.0F;
            return {passed, passed, passed, 1};
        });
        check_colors(stage.picture(effect_volume_plan, scene, effect_volume_role_light, {{.role = effect_volume_role_lamp, .object = barred}}), 0.05, [](std::size_t at, std::size_t index) static {
            const auto seen = [&](std::uint32_t edge) { return bank_seen(5.0 * edge / bars, height_of(at / side, side), 2, index).light; };
            return std::ranges::fold_left(std::views::indices(bars / 2U), 0.0, [&](double held, std::uint32_t bar) { return held + seen((2U * bar) + 1U) - seen(2U * bar); });
        });
    }
}

// --- [FIRE]

TEST_CASE("A flame gives the light its fuel gives, seen close, smaller than a pixel or in a bank of them", "[gpu][volumes]") {
    @autoreleasepool {
        const auto [candles, window, pixels] = GENERATE(table<std::uint32_t, float, std::uint32_t>({{1U, 0.48F, 320U}, {1U, 0.6F, 8U}, {24U, 0.6F, 8U}, {24U, 0.8F, 64U}}));
        CAPTURE(candles, window, pixels);
        const auto bank = std::views::indices(candles) | std::views::transform([](std::uint32_t index) static {
            const auto row = static_cast<float>(index / 6U);
            return candle({.x = (0.08F * static_cast<float>(index % 6U)) - 0.2F, .y = 0.05F * row, .z = -0.09F * row}, static_cast<std::int32_t>(index));
        }) | std::ranges::to<std::vector>();
        auto scene = scene_of(looking({.x = 0, .y = 0.1F, .z = 1}, {window, window}, pixels, pixels), bank, {});
        scene.view.march.samples = 64;
        scene.view.cells = 32;
        const auto light = test::metal::Operation_stage{pixels, pixels}.picture(effect_volume_plan, scene, effect_volume_role_light);
        const auto given = std::pow(double{window} / pixels, 2.0) * std::ranges::fold_left(light | std::views::transform(luminance), 0.0, std::plus{});
        CHECK_THAT(given, WithinRel(candles * candle_light().intensity, 0.1));
    }
}

TEST_CASE("A flame in haze lights the smoke beside it by the square of the distance", "[gpu][volumes]") {
    @autoreleasepool {
        constexpr auto apart = 0.5F;
        constexpr auto width = 0.02F;
        constexpr auto scattering = 0.01F;
        const auto [intensity, middle] = candle_light();
        const auto level = static_cast<float>(middle);
        const std::array volumes{
            candle({}, 0),
            filled({.x = apart - (width / 2), .y = level - (width / 2), .z = -width / 2}, {.x = width, .y = width, .z = width}, {.scattering = {scattering, scattering, scattering}}),
            filled({.x = -5, .y = -5, .z = -5}, {.x = 10, .y = 10, .z = 10}, {.absorption = {1e-6F, 1e-6F, 1e-6F}})
        };
        auto scene = scene_of(looking({.x = apart, .y = level, .z = 1}, {width / 2, width / 2}, side, side), volumes, {});
        scene.view.march.samples = 16;
        scene.view.cells = 32;
        const auto smoke = test::metal::Operation_stage{side, side}.picture(effect_volume_plan, scene, effect_volume_role_light);
        CHECK_THAT(luminance(smoke[(side * side / 2U) + (side / 2U)]), WithinRel(double{scattering} * double{width} / (4 * std::numbers::pi) * intensity / std::pow(double{apart}, 2.0), 0.1));
    }
}

// --- [SMOKE]

TEST_CASE("Smoke folded into sheets of any thickness keeps its matter in any number of steps", "[gpu][volumes]") {
    @autoreleasepool {
        constexpr std::uint32_t pixels = 64U;
        const auto samples = GENERATE(24U, 128U);
        CAPTURE(samples);
        const auto taken = [&](float sheet) {
            auto wisp = filled({.x = -0.5F, .y = -0.5F, .z = -2}, {.x = 1, .y = 1, .z = 1}, {.absorption = {0.02F, 0.02F, 0.02F}});
            wisp.variation = 1;
            wisp.noise.wavelength = {1, 1, 1};
            wisp.noise.octaves = {.roughness = 0.5F, .lacunarity = 2};
            wisp.noise.basis = metal_noise_basis_code_perlin;
            wisp.noise_cells = 64;
            wisp.layers = 1;
            wisp.sheet = sheet;
            wisp.amount = 1 / sheet;
            auto scene = scene_of(looking({}, {1, 1}, pixels, pixels), {&wisp, 1UZ}, {});
            scene.view.march.samples = samples;
            const auto passed = test::metal::Operation_stage{pixels, pixels}.picture(effect_volume_plan, scene, effect_volume_role_transmission);
            return std::ranges::fold_left(passed, 0.0, [](double held, const std::array<float, 4>& texel) static { return held - std::log(double{texel[1]}); });
        };
        const auto thick = taken(0.04F);
        REQUIRE(thick > 0.0);
        CHECK_THAT(taken(0.01F), WithinRel(thick, 0.03));
    }
}

// --- [REFUSALS]

TEST_CASE("A lamp that names a picture nobody gave is refused by its row", "[volumes]") {
    const auto bank = filled(bank_corner, bank_size, fog);
    std::array lamps{sun_overhead(2), sun_overhead(2)};
    lamps[1].picture.handle = 3;
    const auto scene = scene_of(looking({}, {2, 2}, side, side), {&bank, 1UZ}, lamps);
    const scheduling_request request{.width = side, .height = side};
    scheduling_refusal refusal{};
    REQUIRE(effect_volume_plan(&scene, &request, nullptr, 0U, &refusal) == 0U);
    CHECK(std::string_view{refusal.control} == "lamps.picture");
    CHECK(refusal.row == 2U);
    CHECK(refusal.value == 3.0);
}

}
