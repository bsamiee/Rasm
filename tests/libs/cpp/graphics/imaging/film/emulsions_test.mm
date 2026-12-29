#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/imaging/film/emulsions.h"
#include "graphics/imaging/film/frame.h"
#include "graphics/imaging/film/photograph.h"
#include "graphics/imaging/film/stocks.h"
#include "graphics/imaging/presets.h"
#include "metal/image.hxx"
#include "metal/operation.hxx"

namespace imaging {

namespace {

using test::metal::Operation_stage;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr std::uint32_t side = 512U;

auto photographed(const imaging_film_stock& stock) -> imaging_film_photograph {
    imaging_film_photograph photograph{
        .process =
            {.camera = imaging_film_stage_metered,
                .print = imaging_film_stage_metered,
                .printing = imaging_film_printing_timed,
                .projection = imaging_film_projection_xenon,
                .working = shading_color_gamut_rec709},
        .gauge = imaging_film_gauge_still35
    };
    photograph.process.camera.stock = stock;
    return photograph;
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

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A metered gray card on a slide lets through about a tenth of the light", "[gpu][film]") {
    const auto stock = GENERATE(std::cref(imaging_film_stock_ektachrome_100d), std::cref(imaging_film_stock_kodachrome_64));
    test::metal::with_stage(8U, 8U, [&](const Operation_stage& stage) {
        const auto light =
            stage.picture(imaging_film_plan, photographed(stock), imaging_film_role_transmitted, {{.role = imaging_film_role_scene, .object = stage.solid({0.18F, 0.18F, 0.18F, 1.0F})}}).front();
        CHECK(light[1] > 0.05F);
        CHECK(light[1] < 0.2F);
    });
}

TEST_CASE("Even Tri-X at a density of 1 has the rms granularity of 17 its data sheet states through 48 um, in the same clumps at two pitches", "[gpu][film]") {
    test::metal::with_stage(side, side, [](const Operation_stage& stage) static {
        constexpr double published = 0.017;
        constexpr double aperture = 42.5;
        constexpr float exposure = 3.31F;
        const auto light = stage.solid({exposure, exposure, exposure, 1.0F});
        const auto scanned = [&](std::uint32_t pixel) {
            auto photograph = photographed(imaging_film_stock_tri_x_400);
            photograph.whole = {.x = 36'000U / pixel, .y = 24'000U / pixel};
            photograph.camera.grain = {.x = 1.0F, .y = 1.0F, .z = 1.0F};
            return stage.picture(imaging_film_plan, photograph, imaging_film_role_negative, {{.role = imaging_film_role_light, .object = light}});
        };
        const auto coarse = scanned(8U);
        const auto fine = scanned(4U);
        const auto granularity = [&](std::span<const std::array<float, 4>> density, double pixel) {
            const auto [mean, deviation] = moments(averaged(density, static_cast<std::size_t>(std::lround(aperture / pixel))));
            CHECK_THAT(mean, Catch::Matchers::WithinAbs(1.0, 0.05));
            CHECK_THAT(deviation, Catch::Matchers::WithinRel(published, 0.2));
        };
        granularity(coarse, 8.0);
        granularity(fine, 4.0);
        const auto halved = averaged(fine, 2UZ);
        const auto same = std::views::indices(halved.size()) | std::views::transform([&](std::size_t at) { return double{coarse[at / (side / 2U) * side + at % (side / 2U)][0]}; });
        const auto [left, fine_grain] = moments(halved);
        const auto [right, coarse_grain] = moments(same);
        const auto product = [&](double one, double other) { return (one - left) * (other - right); };
        const auto covariance = std::ranges::fold_left(std::views::zip_transform(product, halved, same), 0.0, std::plus{}) / static_cast<double>(halved.size());
        CHECK(covariance / (fine_grain * coarse_grain) > 0.9);
    });
}

}
