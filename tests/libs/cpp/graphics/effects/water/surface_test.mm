#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <initializer_list>
#include <numbers>
#include <ranges>
#include <vector>

#include "graphics/effects/water/surface.h"
#include "metal/operation.hpp"

namespace effects {

namespace {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;

// --- [FIXTURES] ------------------------------------------------------------------------

auto looking_down(float angle, float height = 10.0F) -> shading_camera_view {
    const auto sine = std::sin(angle);
    const auto cosine = std::cos(angle);
    return {
        .camera =
            {.view_to_world = {.rows = {{1.0F, 0.0F, 0.0F, 0.0F}, {0.0F, sine, -cosine, 0.0F}, {0.0F, cosine, sine, 0.0F}, {0.0F, height, 0.0F, 1.0F}}},
                .lens = {.kind = shading_camera_projection_rectilinear, .width = 1U, .height = 1U, .size = {0.001F, 0.001F}}},
        .depth = {.scale = 1.0F, .empty = -1.0F}
    };
}

auto black_water(const shading_camera_view& view) -> effect_water_scene {
    return {
        .look = {.absorption = {1.0F, 1.0F, 1.0F}, .ior = 1.333F, .depth = 100.0F, .breaking = {1.0F, 2.0F}},
        .view = view,
        .surroundings = {.turn = {0.0F, 0.0F, 0.0F, 1.0F}, .gain = {1.0F, 1.0F, 1.0F}},
        .steps = 24U,
        .samples = 4U
    };
}

auto mirrored(double angle, double index = 1.333) -> double {
    const auto entering = std::cos(angle);
    const auto within = std::sqrt((index * index) - std::pow(std::sin(angle), 2.0));
    const auto across = (entering - within) / (entering + within);
    const auto along = (index * index * entering - within) / (index * index * entering + within);
    return 0.5 * ((across * across) + (along * along));
}

auto radians(double degrees) -> double { return degrees * std::numbers::pi / 180.0; }

struct Pond : test::metal::Operation_stage {
    Pond()
        : Operation_stage{1U, 1U} {}

    auto even(float light) const -> id<MTLTexture> _Nonnull {
        return plane({.width = 16U, .height = 16U}, [light](std::uint32_t, std::uint32_t) { return std::array{light, light, light, 1.0F}; });
    }

    auto stack(MTLTextureType type, std::uint32_t side, std::uint32_t slices, auto sample) const -> id<MTLTexture> _Nonnull {
        MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:side height:side mipmapped:NO];
        descriptor.textureType = type;
        descriptor.arrayLength = slices;
        descriptor.storageMode = MTLStorageModeShared;
        const id<MTLTexture> made = [device newTextureWithDescriptor:descriptor];
        REQUIRE(made != nil);
        std::ranges::for_each(std::views::indices(slices), [&](std::uint32_t slice) {
            const auto texel = [&](std::uint32_t at) -> std::array<float, 4> {
                return sample((static_cast<float>(at % side) + 0.5F) / static_cast<float>(side), (static_cast<float>(at / side) + 0.5F) / static_cast<float>(side), slice);
            };
            const auto texels = std::views::indices(side * side) | std::views::transform(texel) | std::ranges::to<std::vector>();
            const auto row = side * sizeof(texels.front());
            [made replaceRegion:MTLRegionMake3D(0U, 0U, 0U, side, side, 1U) mipmapLevel:0U slice:slice withBytes:texels.data() bytesPerRow:row bytesPerImage:row * side];
        });
        return made;
    }

    auto half_lit(std::uint32_t levels) const -> id<MTLTexture> _Nonnull {
        constexpr auto side = 64U;
        constexpr auto dark = 36U;
        MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:side height:side mipmapped:NO];
        descriptor.mipmapLevelCount = levels;
        descriptor.storageMode = MTLStorageModeShared;
        const id<MTLTexture> made = [device newTextureWithDescriptor:descriptor];
        REQUIRE(made != nil);
        std::ranges::for_each(std::views::indices(levels), [&](std::uint32_t level) {
            const auto span = 1U << level;
            const auto across = side / span;
            const auto texels = std::views::indices(across * across) | std::views::transform([&](std::uint32_t at) {
                const auto end = (at % across + 1U) * span;
                const auto lit = 100.0F * static_cast<float>(std::min(end > dark ? end - dark : 0U, span)) / static_cast<float>(span);
                return std::array{lit, lit, lit, 1.0F};
            }) | std::ranges::to<std::vector>();
            [made replaceRegion:MTLRegionMake2D(0U, 0U, across, across) mipmapLevel:level withBytes:texels.data() bytesPerRow:across * sizeof(texels.front())];
        });
        return made;
    }

    auto light(const effect_water_scene& scene, std::initializer_list<test::metal::Supplied> supplied) const -> double {
        return double{picture(effect_water_plan, scene, effect_water_role_picture, supplied).front()[1]};
    }
};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(Pond, "Still black water returns the share of an even sky that Fresnel gives", "[gpu][water]") {
    const auto degrees = GENERATE(0.0, 40.0, 70.0);
    CAPTURE(degrees);
    @autoreleasepool {
        const auto scene = black_water(looking_down(static_cast<float>(radians(degrees))));
        CHECK_THAT(light(scene, {{effect_water_role_surroundings, even(1.0F)}}), WithinAbs(mirrored(radians(degrees)), 0.004));
    }
}

TEST_CASE_METHOD(Pond, "A level look from under the crests ends on the first one that rises to the eye", "[gpu][water]") {
    constexpr auto length = 64.0F;
    constexpr auto steepness = 2.0F * std::numbers::pi_v<float> / length;
    @autoreleasepool {
        auto scene = black_water(looking_down(std::numbers::pi_v<float> / 2.0F, 0.5F));
        scene.bands = {.sizes = {length}, .heights = {std::numbers::sqrt2_v<float> / 2.0F}, .slopes = {{0.0F, 0.5F * steepness * steepness, 0.0F}}, .count = 1U};
        const auto waves = stack(MTLTextureType2DArray, 64U, effect_water_band_planes, [](float, float down, std::uint32_t slice) static {
            const auto turn = 2.0F * std::numbers::pi_v<float> * down;
            return slice == 0U ? std::array{0.0F, std::sin(turn), 0.0F, 0.0F} : std::array{0.0F, steepness * std::cos(turn), 0.0F, 0.0F};
        });
        const auto rising = std::atan(double{steepness} * std::sqrt(0.75));
        CHECK_THAT(light(scene, {{effect_water_role_surroundings, even(1.0F)}, {effect_water_role_waves, waves}}), WithinAbs(mirrored((std::numbers::pi / 2.0) - rising), 0.05));
    }
}

TEST_CASE_METHOD(Pond, "Ripples lean the water by the slope of their heights", "[gpu][water]") {
    constexpr auto reach = 4.0F;
    @autoreleasepool {
        auto scene = black_water(looking_down(static_cast<float>(radians(70.0))));
        const auto slope = static_cast<float>(std::tan(radians(30.0)));
        const auto met = -10.0F * static_cast<float>(std::tan(radians(70.0)));
        scene.ripples = {.corner = {-0.5F * reach, met - (0.5F * reach)}, .size = {reach, reach}, .highest = 0.5F * reach};
        const auto heights = stack(MTLTextureType3D, 16U, 1U, [&](float, float down, std::uint32_t) { return std::array{slope * reach * (0.5F - down), 0.0F, 0.0F, 0.0F}; });
        CHECK_THAT(light(scene, {{effect_water_role_surroundings, even(1.0F)}, {effect_water_role_ripples, heights}}), WithinAbs(mirrored(radians(40.0)), 0.004));
    }
}

TEST_CASE_METHOD(Pond, "Rough water mirrors as wide a part of the whole picture without smaller levels as with them", "[gpu][water]") {
    @autoreleasepool {
        auto scene = black_water(looking_down(0.0F));
        scene.look.roughness = 0.3F;
        scene.whole = looking_down(0.0F);
        scene.whole.camera.lens = {.kind = shading_camera_projection_rectilinear, .width = 64U, .height = 64U, .size = {1.0F, 1.0F}};
        const auto shown = [&](std::uint32_t levels) { return light(scene, {{effect_water_role_scene, even(0.0F)}, {effect_water_role_whole, half_lit(levels)}}); };
        const auto leveled = shown(7U);
        REQUIRE(leveled > 0.1);
        CHECK_THAT(shown(1U), WithinRel(leveled, 0.25));
    }
}

TEST_CASE_METHOD(Pond, "Ripples too small to draw spread the sun as Cox and Munk measured", "[gpu][water]") {
    constexpr auto variance = 0.02;
    constexpr auto radius = 0.00465F;
    @autoreleasepool {
        auto scene = black_water(looking_down(0.0F));
        scene.bands.finer = {static_cast<float>(variance), static_cast<float>(variance), 0.0F};
        const auto radiance = static_cast<float>(1.0 / (std::numbers::pi * std::pow(std::sin(double{radius}), 2.0)));
        const metal_light sun{.shape = metal_light_shape_distant, .center = {0.0F, 1.0F, 0.0F}, .angular_radius = radius, .radiance = {radiance, radiance, radiance}};
        scene.lamps = &sun;
        scene.lamp_count = 1U;
        CHECK_THAT(light(scene, {{effect_water_role_surroundings, even(0.0F)}}), WithinRel(mirrored(0.0) / (8.0 * std::numbers::pi * variance), 0.1));
    }
}

}
