#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <complex>
#include <cstddef>
#include <functional>
#include <numbers>
#include <numeric>
#include <ranges>
#include <vector>

#include "dispatch.hpp"

namespace {

using Catch::Matchers::WithinAbs;
using shading::probe;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr double precision = 1e-3;
constexpr std::array amounts{0.0F, 0.25F, 0.5F, 0.75F, 1.0F};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto transformed(const std::array<std::array<double, 3>, 3>& rows, std::array<double, 3> value) -> std::array<double, 3> {
    const auto dot = [&value](const std::array<double, 3>& row) { return std::inner_product(row.begin(), row.end(), value.begin(), 0.0); };
    return {dot(rows[0]), dot(rows[1]), dot(rows[2])};
}

auto oklab(const std::array<float, 4>& color) -> std::array<double, 3> {
    const auto cone = transformed(
        {{{0.4122214708, 0.5363325363, 0.0514459929}, {0.2119034982, 0.6806995451, 0.1073969566}, {0.0883024619, 0.2817188376, 0.6299787005}}}, {double(color[0]), double(color[1]), double(color[2])});
    return transformed({{{0.2104542553, 0.7936177850, -0.0040720468}, {1.9779984951, -2.4285922050, 0.4505937099}, {0.0259040371, 0.7827717662, -0.8086757660}}},
        {std::cbrt(cone[0]), std::cbrt(cone[1]), std::cbrt(cone[2])});
}

auto linear_srgb(double lightness, double chroma, double degrees) -> std::array<float, 4> {
    const auto hue = std::polar(chroma, degrees * std::numbers::pi / 180.0);
    const auto cone = transformed({{{1.0, 0.3963377774, 0.2158037573}, {1.0, -0.1055613458, -0.0638541728}, {1.0, -0.0894841775, -1.2914855480}}}, {lightness, hue.real(), hue.imag()});
    const auto rgb = transformed({{{4.0767416621, -3.3077115913, 0.2309699292}, {-1.2684380046, 2.6097574011, -0.3413193965}, {-0.0041960863, -0.7034186147, 1.7076147010}}},
        {std::pow(cone[0], 3), std::pow(cone[1], 3), std::pow(cone[2], 3)});
    return {float(rgb[0]), float(rgb[1]), float(rgb[2]), 1.0F};
}

auto hue_of(const std::array<double, 3>& lab) -> std::complex<double> { return {lab[1], lab[2]}; }

auto start_of(double chroma) -> std::array<float, 4> { return linear_srgb(0.5, chroma, 30); }

auto finish() -> std::array<float, 4> { return linear_srgb(0.7, 0.09, 200); }

auto mixed_from(double chroma) -> std::vector<std::array<float, 4>> {
    const auto inputs = amounts | std::views::transform([chroma](float amount) {
        return shading_mix_input{.from = std::bit_cast<packed_float4>(start_of(chroma)), .to = std::bit_cast<packed_float4>(finish()), .amount = amount};
    }) | std::ranges::to<std::vector>();
    return probe<std::array<float, 4>>("perceptual_probe", inputs.size(), inputs);
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Perceptual mixing returns its endpoints unchanged and blends Oklab lightness and chroma linearly between them", "[gpu][shading][color]") {
    const auto chroma = GENERATE(0.0, 5e-4, 0.06);
    CAPTURE(chroma);
    const auto mixes = mixed_from(chroma);
    const auto start = oklab(start_of(chroma));
    const auto end = oklab(finish());
    CHECK(mixes.front() == start_of(chroma));
    CHECK(mixes.back() == finish());
    std::ranges::for_each(std::views::iota(1UZ, amounts.size() - 1U), [&](std::size_t at) {
        const auto amount = double(amounts[at]);
        const auto mixed = oklab(mixes[at]);
        CAPTURE(amount);
        CHECK_THAT(mixed[0], WithinAbs(std::lerp(start[0], end[0], amount), precision));
        CHECK_THAT(std::abs(hue_of(mixed)), WithinAbs(std::lerp(std::abs(hue_of(start)), std::abs(hue_of(end)), amount), precision));
        CHECK(mixes[at][3] == 1.0F);
    });
}

TEST_CASE("Perceptual mixing turns hue forward along the shorter arc as the amount grows", "[gpu][shading][color]") {
    const auto mixes = mixed_from(0.06);
    const auto start = hue_of(oklab(start_of(0.06)));
    const double sweep = std::arg(hue_of(oklab(finish())) * std::conj(start));
    const auto turned = std::views::iota(1UZ, amounts.size() - 1U)
                        | std::views::transform([&](std::size_t at) { return std::arg(hue_of(oklab(mixes[at])) * std::conj(start)) / sweep; })
                        | std::ranges::to<std::vector>();
    CAPTURE(turned);
    CHECK(turned.front() > 0.0);
    CHECK(turned.back() < 1.0);
    CHECK(std::ranges::adjacent_find(turned, std::ranges::greater_equal{}) == turned.end());
}

TEST_CASE("Perceptual mixing from gray takes the end hue at every amount", "[gpu][shading][color]") {
    const auto mixes = mixed_from(0.0);
    const auto end = hue_of(oklab(finish()));
    std::ranges::for_each(std::views::iota(1UZ, amounts.size() - 1U), [&](std::size_t at) {
        const auto mixed = hue_of(oklab(mixes[at]));
        CAPTURE(amounts[at]);
        CHECK_THAT(std::arg(mixed * std::conj(end)), WithinAbs(0.0, precision / std::abs(mixed)));
    });
}

}
