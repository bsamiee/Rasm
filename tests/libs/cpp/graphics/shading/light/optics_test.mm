#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/shading/dispatch.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/shading/light/optics.h"
#include "graphics/shading/surfaces/substances.h"
}

namespace {

using Catch::Matchers::WithinAbs;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array spectral_cases{shading_spectral_case_indices, shading_spectral_case_colored, shading_spectral_case_neutral};

// --- [TYPES] ---------------------------------------------------------------------------

struct Spectrum {
    metal_refractive_index curve;
    std::array<double, 3> indices;
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(shading::Probes, "A convex lens normal follows the slope of a circular profile across rounded and continuous corners", "[gpu][shading][optics]") {
    constexpr float reach = 0.25F;
    constexpr std::array points{std::array{52.0F, 5.0F}, std::array{-20.0F, -33.0F}, std::array{47.0F, -28.0F}};
    constexpr auto modes = 2UZ;
    const auto inputs = std::views::indices(points.size() * modes) | std::views::transform([&points](std::size_t at) {
        return shading_lens_input{.point = std::bit_cast<packed_float2>(points[at / modes]), .corner_radius = 24, .continuous = static_cast<std::uint32_t>(at % modes)};
    }) | std::ranges::to<std::vector>();
    const auto result = probe<std::array<float, 4>>("lens_probe", inputs.size(), inputs, std::array{reach});
    std::ranges::for_each(std::views::zip(inputs, result), [](const auto& entry) static {
        const auto& [input, actual] = entry;
        CAPTURE(input.point.x, input.point.y, input.continuous);
        REQUIRE(std::hypot(actual[2], actual[3]) > 0.05F);
        CHECK_THAT(double(actual[0]), WithinAbs(double(actual[2]), 1e-3));
        CHECK_THAT(double(actual[1]), WithinAbs(double(actual[3]), 1e-3));
    });
}

TEST_CASE_METHOD(shading::Probes, "Visible wavelengths disperse in refractive index order without tinting a uniform translucent surface", "[gpu][shading][optics]") {
    const std::array published{
        Spectrum{.curve = dielectric_n_bk7.index, .indices = {1.52238, 1.51680, 1.51432}},
        Spectrum{.curve = dielectric_n_sf11.index, .indices = {1.80645, 1.78472, 1.77596}},
        Spectrum{.curve = dielectric_diamond.index, .indices = {2.4354, 2.4175, 2.4099}},
        Spectrum{.curve = dielectric_water.index, .indices = {1.33712, 1.33300, 1.33115}}
    };
    const auto glasses =
        published | std::views::transform([](const Spectrum& substance) static { return metal_lens_glass{.curve = substance.curve, .index = 1.5F, .spread = 5.0F}; }) | std::ranges::to<std::vector>();
    const auto result = probe<std::array<float, 4>, spectral_cases>("spectral_probe", glasses.size(), glasses);
    std::ranges::for_each(result.zip(published), [](const auto& observation) static {
        const auto& [sample, indices, colored, neutral] = observation;
        const auto& [curve, expected] = sample;
        CAPTURE(expected);
        CHECK_THAT(std::span{indices}.first(expected.size()), Catch::Matchers::RangeEquals(expected, test::Tolerance{5e-4}));
        CHECK(colored[3] > 0.0F);
        const std::array premultiplied{0.25F * colored[3], 0.5F * colored[3], 0.75F * colored[3]};
        CHECK_THAT(std::span{colored}.first(premultiplied.size()), Catch::Matchers::RangeEquals(premultiplied, test::Tolerance{2e-6}));
        CHECK(neutral[0] > neutral[1]);
        CHECK(neutral[1] > neutral[2]);
        CHECK_THAT(neutral[3], WithinAbs(1.0, 1e-6));
    });
}

TEST_CASE_METHOD(shading::Probes, "Monochromatic transmission displaces the coverage ramp by where the ray of Snell's law meets the flat back of the lens", "[gpu][shading][optics]") {
    const double theta = std::asin(0.6);
    const double refracted = std::asin(std::sin(theta) / 1.5);
    const double alpha = 0.75 - (0.05 * 12.0 * std::tan(theta - refracted));
    const auto result =
        probe<std::array<float, 4>, std::array{shading_spectral_case_colored}>("spectral_probe", 1, std::array{metal_lens_glass{.curve = dielectric_n_bk7.index, .index = 1.5F, .spread = 0.0F}});
    CHECK_THAT(result.front(), Catch::Matchers::RangeEquals(std::array{0.25 * alpha, 0.5 * alpha, 0.75 * alpha, alpha}, test::Tolerance{2e-6}));
}

TEST_CASE_METHOD(shading::Probes, "A frosted lens spreads light symmetrically without changing the total weight", "[gpu][shading][optics]") {
    const auto result = probe<std::array<float, 4>, std::array{shading_spectral_case_frost}>("spectral_probe", 1, std::array{metal_lens_glass{}});
    const auto [x, y, squared_radius, mass] = result.front();
    CHECK_THAT(x, WithinAbs(0, 1e-6));
    CHECK_THAT(y, WithinAbs(0, 1e-6));
    CHECK(squared_radius > 0);
    CHECK_THAT(mass, WithinAbs(1, 1e-6));
}

}
