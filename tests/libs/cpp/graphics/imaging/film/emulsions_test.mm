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
#include <numeric>
#include <ranges>
#include <span>
#include <vector>

#include "metal/operation.hpp"

extern "C" {
#include "graphics/imaging/film/emulsions.h"
#include "graphics/imaging/film/frame.h"
#include "graphics/imaging/film/photograph.h"
#include "graphics/imaging/film/presets.h"
#include "graphics/imaging/film/stocks.h"
}

namespace imaging {

namespace {

using test::metal::Operation_stage;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr std::uint32_t side = 512U;

auto photographed(const Film_stock& stock) -> Film_photograph {
    Film_photograph photograph{
        .process = {.camera = film_stage_metered, .print = film_stage_metered, .printing = film_printing_timed, .projection = film_projection_xenon, .working = rec709_gamut},
        .gauge = film_gauge_still35
    };
    photograph.process.camera.stock = stock;
    return photograph;
}

auto even(const Operation_stage& stage, float light) -> id<MTLTexture> {
    return stage.plane([light](std::uint32_t, std::uint32_t) { return std::array{light, light, light, 1.0F}; });
}

auto averaged(std::span<const std::array<float, 4>> pixels, std::size_t block) -> std::vector<double> {
    const auto across = side / block;
    return std::views::indices(across * across) | std::views::transform([=](std::size_t at) {
        const auto sum = std::ranges::fold_left(std::views::indices(block * block), 0.0, [&](double held, std::size_t tap) {
            return held + double{pixels[(at / across * block + tap / block) * side + at % across * block + tap % block][0]};
        });
        return sum / static_cast<double>(block * block);
    }) | std::ranges::to<std::vector>();
}

auto mean(std::span<const double> values) -> double { return std::ranges::fold_left(values, 0.0, std::plus{}) / static_cast<double>(values.size()); }

auto covariance(std::span<const double> first, std::span<const double> second) -> double {
    const auto product = [left = mean(first), right = mean(second)](double one, double other) { return (one - left) * (other - right); };
    return std::transform_reduce(first.begin(), first.end(), second.begin(), 0.0, std::plus{}, product) / static_cast<double>(first.size());
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A metered gray card on a slide lets through about a tenth of the light", "[gpu][film]") {
    const auto stock = GENERATE(std::cref(film_stock_ektachrome_100d), std::cref(film_stock_kodachrome_64));
    @autoreleasepool {
        const Operation_stage stage{8U, 8U};
        const auto light = stage.picture(imaging_film_plan, photographed(stock), film_role_transmitted, {{.role = film_role_scene, .object = even(stage, 0.18F)}}).front();
        CHECK(light[1] > 0.05F);
        CHECK(light[1] < 0.2F);
    }
}

TEST_CASE("Two paints that part in daylight match under a lamp with no light where they differ", "[gpu][film]") {
    @autoreleasepool {
        constexpr float shortest = 0.4F;
        constexpr float interval = 0.01F;
        constexpr NSUInteger bands = 31U;
        const Operation_stage stage{1U, 1U};
        const auto green = [&](Film_photograph photograph, float notch) {
            MTLTextureDescriptor* const descriptor = [[MTLTextureDescriptor alloc] init];
            descriptor.textureType = MTLTextureType2DArray;
            descriptor.pixelFormat = MTLPixelFormatR32Float;
            descriptor.arrayLength = bands;
            descriptor.storageMode = MTLStorageModeShared;
            const id<MTLTexture> paint = [stage.device newTextureWithDescriptor:descriptor];
            std::ranges::for_each(std::views::indices(bands), [&](NSUInteger band) {
                const float reflected = std::abs(shortest + interval * static_cast<float>(band) - 0.55F) < 0.025F ? notch : 0.5F;
                [paint replaceRegion:MTLRegionMake2D(0U, 0U, 1U, 1U) mipmapLevel:0U slice:band withBytes:&reflected bytesPerRow:sizeof(reflected) bytesPerImage:sizeof(reflected)];
            });
            photograph.exposure = {.light = film_light_code_reflectance, .shortest = shortest, .interval = interval};
            return stage.picture(imaging_film_plan, photograph, film_role_light, {{.role = film_role_spectrum, .object = paint}}).front()[1];
        };
        const auto daylight = photographed(film_stock_portra_400);
        auto diodes = daylight;
        diodes.process.camera.lamp.spectrum = {.shortest = 0.38F, .interval = 0.005F, .count = film_spectrum_limit};
        std::ranges::for_each(std::views::enumerate(diodes.process.camera.lamp.spectrum.values), [](const auto& row) static {
            const auto& [at, power] = row;
            power = std::abs(0.38F + 0.005F * static_cast<float>(at) - 0.55F) < 0.04F ? 0.0F : 1.0F;
        });
        CHECK(green(daylight, 0.1F) < 0.8F * green(daylight, 0.5F));
        CHECK_THAT(green(diodes, 0.1F), Catch::Matchers::WithinRel(green(diodes, 0.5F), 1e-4F));
    }
}

TEST_CASE("Even Tri-X at a density of 1 has the rms granularity of 17 its data sheet states through 48 um, in the same clumps at two pitches", "[gpu][film]") {
    @autoreleasepool {
        constexpr double published = 0.017;
        constexpr double aperture = 42.5;
        constexpr float exposure = 3.31F;
        const Operation_stage stage{side, side};
        const auto light = even(stage, exposure);
        const auto scanned = [&](std::uint32_t pixel) {
            auto photograph = photographed(film_stock_tri_x_400);
            photograph.width = 36'000U / pixel;
            photograph.height = 24'000U / pixel;
            photograph.camera.grain = {1.0F, 1.0F, 1.0F};
            return stage.picture(imaging_film_plan, photograph, film_role_negative, {{.role = film_role_light, .object = light}});
        };
        const auto coarse = scanned(8U);
        const auto fine = scanned(4U);
        const auto granularity = [&](std::span<const std::array<float, 4>> density, double pixel) {
            const auto readings = averaged(density, static_cast<std::size_t>(std::lround(aperture / pixel)));
            CHECK_THAT(mean(readings), Catch::Matchers::WithinAbs(1.0, 0.05));
            CHECK_THAT(std::sqrt(covariance(readings, readings)), Catch::Matchers::WithinRel(published, 0.2));
        };
        granularity(coarse, 8.0);
        granularity(fine, 4.0);
        const auto halved = averaged(fine, 2UZ);
        const auto same =
            std::views::indices(halved.size()) | std::views::transform([&](std::size_t at) { return double{coarse[at / (side / 2U) * side + at % (side / 2U)][0]}; }) | std::ranges::to<std::vector>();
        CHECK(covariance(halved, same) / std::sqrt(covariance(halved, halved) * covariance(same, same)) > 0.9);
    }
}

}
