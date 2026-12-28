#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <cmath>
#include <numbers>

extern "C" {
#include "graphics/imaging/camera/aperture.h"
}

namespace {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("An opening takes the shape and turn measured at the stops of its lens, and stays as large as a circle", "[iris]") {
    const imaging_iris_closing closing{.stops = {{.f_number = 2.0F}, {.f_number = 4.0F, .roundness = -0.4F, .turn = 0.2F}, {.f_number = 8.0F, .roundness = 0.6F, .turn = 0.5F}}, .count = 3};
    const auto [f_number, roundness, turn] = GENERATE(table<float, double, double>({{1.4F, 0.0, 0.0}, {4.0F, -0.4, 0.2}, {5.656854F, 0.1, 0.35}, {22.0F, 0.6, 0.5}}));
    const auto blades = GENERATE(5, 10, 15);
    CAPTURE(f_number, blades);
    const auto iris = imaging_iris_closed({.blades = blades, .rotation = 0.3F, .squeeze = 1.0F}, closing, f_number);
    CHECK_THAT(double{iris.roundness}, WithinAbs(roundness, 1e-5));
    CHECK_THAT(double{iris.rotation}, WithinAbs(0.3 + turn, 1e-5));
    const double chord = 2.0 * std::sin(std::numbers::pi / blades);
    const double arc = 2.0 * std::asin(0.5 * roundness * chord);
    const double segment = std::abs(roundness) > 0.0 ? 0.5 * (arc - std::sin(arc)) / (roundness * roundness) : 0.0;
    const double unit_area = blades * (0.5 * std::sin(2.0 * std::numbers::pi / blades) + segment);
    CHECK_THAT(unit_area * double{iris.circumradius} * double{iris.circumradius}, WithinRel(std::numbers::pi, 1e-5));
}
