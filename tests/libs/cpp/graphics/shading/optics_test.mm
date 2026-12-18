#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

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
#include <utility>
#include <vector>

#include "catch2/tolerance.hpp"
#include "dispatch.hpp"

namespace {

using Catch::Matchers::WithinAbs;
using shading::probe;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array spectral_cases{shading_spectral_case_indices, shading_spectral_case_colored, shading_spectral_case_neutral};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A convex lens normal follows the slope of a circular profile across rounded and continuous corners", "[gpu][shading][optics]") {
    constexpr float reach = 0.25F;
    constexpr std::array points{std::array{52.0F, 5.0F}, std::array{-20.0F, -33.0F}, std::array{47.0F, -28.0F}};
    const auto inputs = points
                        | std::views::transform([](const auto& coordinates) static {
                              return std::views::indices(2U) | std::views::transform([point = std::bit_cast<packed_float2>(coordinates)](std::uint32_t continuous) {
                                  return shading_lens_input{.point = point, .corner_radius = 24, .continuous = continuous};
                              });
                          })
                        | std::views::join
                        | std::ranges::to<std::vector>();
    const auto result = probe<std::array<float, 4>>("lens_probe", inputs.size(), inputs, std::array{reach});
    std::ranges::for_each(std::views::zip(inputs, result), [](const auto& entry) static {
        const auto [input, actual] = entry;
        CAPTURE(input.point.x, input.point.y, input.continuous);
        REQUIRE(std::hypot(actual[2], actual[3]) > 0.05F);
        CHECK_THAT(double(actual[0]), WithinAbs(double(actual[2]), 1e-3));
        CHECK_THAT(double(actual[1]), WithinAbs(double(actual[3]), 1e-3));
    });
}

TEST_CASE("Visible wavelengths disperse in refractive index order without tinting a uniform translucent surface", "[gpu][shading][optics]") {
    constexpr std::array<std::uint32_t, 5> materials{0U, 1U, 2U, 3U, 4U};
    const auto result = probe<std::array<float, 4>, spectral_cases>("spectral_probe", materials.size(), materials);
    constexpr std::array published{
        std::array{1.52238, 1.51680, 1.51432}, std::array{1.52860, 1.52249, 1.51982}, std::array{1.80645, 1.78472, 1.77596}, std::array{2.4354, 2.4175, 2.4099}, std::array{1.33712, 1.33300, 1.33115}
    };
    std::ranges::for_each(std::views::indices(materials.size()), [&](std::size_t material) {
        CAPTURE(material);
        const auto reading = [&](shading_spectral_case read) -> const std::array<float, 4>& { return result[(material * spectral_cases.size()) + std::to_underlying(read)]; };
        CHECK_THAT(std::span{reading(shading_spectral_case_indices)}.first(3), Catch::Matchers::RangeEquals(published[material], test::Tolerance{5e-4}));
        const auto& colored = reading(shading_spectral_case_colored);
        CHECK(colored[3] > 0.0F);
        CHECK_THAT(std::span{colored}.first<3>(), Catch::Matchers::RangeEquals(std::array{0.25F * colored[3], 0.5F * colored[3], 0.75F * colored[3]}, test::Tolerance{2e-6}));
        const auto& neutral = reading(shading_spectral_case_neutral);
        CHECK(neutral[0] > neutral[1]);
        CHECK(neutral[1] > neutral[2]);
        CHECK_THAT(neutral[3], WithinAbs(1.0, 1e-6));
    });
}

TEST_CASE("Monochromatic transmission displaces the coverage ramp by the angle from Snell's law", "[gpu][shading][optics]") {
    const double theta = std::asin(0.6);
    const double refracted = std::asin(std::sin(theta) / 1.5);
    const double alpha = 0.75 - (0.05 * 12.0 * std::sin(theta - refracted));
    const auto result = probe<std::array<float, 4>, std::array{shading_spectral_case_monochromatic}>("spectral_probe", 1, std::array{0U});
    CHECK_THAT(result.front(), Catch::Matchers::RangeEquals(std::array{0.25 * alpha, 0.5 * alpha, 0.75 * alpha, alpha}, test::Tolerance{2e-6}));
}

TEST_CASE("A frosted lens spreads light symmetrically without changing the total weight", "[gpu][shading][optics]") {
    const auto result = probe<std::array<float, 4>, std::array{shading_spectral_case_frost}>("spectral_probe", 1, std::array{0U});
    const auto [x, y, squared_radius, mass] = result.front();
    CHECK_THAT(x, WithinAbs(0, 1e-6));
    CHECK_THAT(y, WithinAbs(0, 1e-6));
    CHECK(squared_radius > 0);
    CHECK_THAT(mass, WithinAbs(1, 1e-6));
}

}
