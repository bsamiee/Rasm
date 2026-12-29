#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <complex>
#include <cstddef>
#include <numbers>
#include <numeric>
#include <ranges>
#include <vector>

#include "data/parameters/vectors.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/dispatch.hxx"
#include "graphics/shading/probes.h"
#include "testing/tolerance.hxx"

namespace {

using Catch::Matchers::WithinAbs;

// --- [VALUES] --------------------------------------------------------------------------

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

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(graphics::shading::Probes, "Perceptual mixing blends Oklab lightness and chroma linearly and turns hue forward along the shorter arc", "[gpu][shading][color]") {
    const auto chroma = GENERATE(0.0, 5e-4, 0.06);
    CAPTURE(chroma);
    const auto from = linear_srgb(0.5, chroma, 30);
    const auto to = linear_srgb(0.7, 0.09, 200);
    const auto inputs = amounts
                        | std::views::transform([&](float amount) { return shading_mix_input{.from = std::bit_cast<packed_float4>(from), .to = std::bit_cast<packed_float4>(to), .amount = amount}; })
                        | std::ranges::to<std::vector>();
    const auto mixes = probe<std::array<float, 4>>("perceptual_probe", inputs.size(), inputs);
    CHECK(mixes.front() == from);
    CHECK(mixes.back() == to);
    const auto start = oklab(from);
    const auto end = oklab(to);
    const double sweep = std::arg(hue_of(end) * std::conj(hue_of(start)));
    const auto turned = std::views::iota(1UZ, amounts.size() - 1U) | std::views::transform([&](std::size_t at) {
        const auto amount = double(amounts[at]);
        const auto mixed = oklab(mixes[at]);
        const auto hue = hue_of(mixed);
        CAPTURE(amount);
        CHECK_THAT(mixed[0], WithinAbs(std::lerp(start[0], end[0], amount), precision));
        CHECK_THAT(std::abs(hue), WithinAbs(std::lerp(std::abs(hue_of(start)), std::abs(hue_of(end)), amount), precision));
        CHECK(mixes[at][3] == 1.0F);
        CHECK((chroma > 0 || std::abs(std::arg(hue * std::conj(hue_of(end)))) < precision / std::abs(hue)));
        return chroma > 0 ? std::arg(hue * std::conj(hue_of(start))) / sweep : amount;
    }) | std::ranges::to<std::vector>();
    CAPTURE(turned);
    CHECK(turned.front() > 0.0);
    CHECK(turned.back() < 1.0);
    CHECK(std::ranges::adjacent_find(turned, std::ranges::greater_equal{}) == turned.end());
}

TEST_CASE("A color moves from one white to another as CAT16 states, and stays where the eye takes no part of it", "[shading][color]") {
    constexpr packed_float3 illuminant_a{.x = 1.0985F, .y = 1.0F, .z = 0.35585F};
    constexpr packed_float3 illuminant_d65{.x = 0.95047F, .y = 1.0F, .z = 1.08883F};
    constexpr packed_float3 color{.x = 0.3F, .y = 0.4F, .z = 0.2F};
    constexpr packed_float3 adapted{.x = 0.262814F, .y = 0.402911F, .z = 0.59809F};
    const auto [from, adaptation, want] = GENERATE_COPY(table<packed_float3, float, packed_float3>({{color, 1.0F, adapted}, {illuminant_a, 1.0F, illuminant_d65}, {color, 0.0F, color}}));
    CAPTURE(adaptation);
    const auto moved = std::bit_cast<std::array<float, 3>>(shading_white_converted(from, illuminant_a, illuminant_d65, adaptation));
    CHECK_THAT(moved, Catch::Matchers::RangeEquals(std::bit_cast<std::array<float, 3>>(want), test::Tolerance{1e-4}));
}

}
