#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/shading/color/spectra.h"
#include "graphics/shading/dispatch.hxx"
#include "graphics/shading/probes.h"
#include "graphics/shading/surfaces/substances.h"
#include "testing/tolerance.hxx"

namespace {

using Catch::Matchers::WithinAbs;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array spectral_cases{shading_spectral_case_indices, shading_spectral_case_colored, shading_spectral_case_neutral};

// --- [TYPES] ---------------------------------------------------------------------------

struct Spectrum {
    shading_optical_index curve;
    std::array<double, 3> indices;
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(graphics::shading::Probes, "Visible wavelengths disperse in refractive index order without tinting a uniform translucent surface", "[gpu][shading][optics]") {
    const std::array published{
        Spectrum{.curve = shading_dielectric_n_bk7.index, .indices = {1.52238, 1.51680, 1.51432}},
        Spectrum{.curve = shading_dielectric_n_sf11.index, .indices = {1.80645, 1.78472, 1.77596}},
        Spectrum{.curve = shading_dielectric_diamond.index, .indices = {2.4354, 2.4175, 2.4099}},
        Spectrum{.curve = shading_dielectric_water.index, .indices = {1.33712, 1.33300, 1.33115}}
    };
    const auto curves = published | std::views::transform(&Spectrum::curve) | std::ranges::to<std::vector>();
    const auto result = probe<std::array<float, 4>, spectral_cases>("spectral_probe", curves.size(), curves);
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

}
