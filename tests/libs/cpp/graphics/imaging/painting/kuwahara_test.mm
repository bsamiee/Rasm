#include <array>
#include <cstdint>
#include <span>

#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include "graphics/imaging/painting/kuwahara.h"
#include "metal/operation.hxx"
#include "testing/tolerance.hxx"

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A brush spreads a point as far as its radius at each place and leaves the coverage alone", "[gpu][painting]") {
    constexpr std::uint32_t side = 9U;
    test::metal::with_stage(side, side, [](const test::metal::Operation_stage& stage) static {
        constexpr auto middle = side / 2U;
        constexpr float radius = 2.25F;
        const auto point = [](std::uint32_t x, std::uint32_t y) static {
            const float light = x == middle && y == middle ? 1.0F : 0.0F;
            const float alpha = light > 0.0F ? 1.0F : 0.25F;
            return std::array{light, 0.5F * alpha, 0.0F, alpha};
        };
        const auto radii = stage.plane({.width = side, .height = 1U}, [](std::uint32_t x, std::uint32_t) static { return std::array{x >= middle ? 1.0F : 0.0F, 0.0F, 0.0F, 1.0F}; });
        const auto shown = stage.picture(imaging_kuwahara_plan,
            imaging_kuwahara{.radius = radius / side, .sharpness = 1.0F},
            imaging_kuwahara_role_finished,
            {{.role = imaging_kuwahara_role_picture, .object = stage.plane(point)}, {.role = imaging_kuwahara_role_radii, .object = radii}});
        stage.each_pixel(shown, [&](std::uint32_t column, std::uint32_t row, const std::array<float, 4>& pixel) {
            const auto away = [](std::uint32_t place) static { return static_cast<float>(place) - static_cast<float>(middle); };
            const auto [x, y] = std::array{away(column), away(row)};
            const auto source = point(column, row);
            CAPTURE(x, y);
            CHECK((pixel[0] > 0.0F) == (x >= 0.0F && x * x + y * y <= radius * radius));
            CHECK(pixel[0] < 1.0F);
            CHECK_THAT(std::span{pixel}.last<3>(), Catch::Matchers::RangeEquals(std::span{source}.last<3>(), test::Tolerance{.absolute = 1e-6}));
        });
    });
}

}
