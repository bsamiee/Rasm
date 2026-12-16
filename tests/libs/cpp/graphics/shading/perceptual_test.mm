#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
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

#include "catch2/tolerance.hpp"
#include "dispatch.hpp"

namespace {

using shading::probe;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto transformed(const std::array<std::array<double, 3>, 3>& rows, std::array<double, 3> value) -> std::array<double, 3> {
    const auto dot = [&value](const std::array<double, 3>& row) { return std::inner_product(row.begin(), row.end(), value.begin(), 0.0); };
    return {dot(rows[0]), dot(rows[1]), dot(rows[2])};
}

auto oklab(std::array<double, 3> rgb) -> std::array<double, 3> {
    const auto cone = transformed({{{0.4122214708, 0.5363325363, 0.0514459929}, {0.2119034982, 0.6806995451, 0.1073969566}, {0.0883024619, 0.2817188376, 0.6299787005}}}, rgb);
    return transformed({{{0.2104542553, 0.7936177850, -0.0040720468}, {1.9779984951, -2.4285922050, 0.4505937099}, {0.0259040371, 0.7827717662, -0.8086757660}}},
        {std::cbrt(cone[0]), std::cbrt(cone[1]), std::cbrt(cone[2])});
}

auto linear_srgb(double lightness, std::complex<double> chroma) -> std::array<double, 3> {
    const auto cone = transformed({{{1.0, 0.3963377774, 0.2158037573}, {1.0, -0.1055613458, -0.0638541728}, {1.0, -0.0894841775, -1.2914855480}}}, {lightness, chroma.real(), chroma.imag()});
    return transformed({{{4.0767416621, -3.3077115913, 0.2309699292}, {-1.2684380046, 2.6097574011, -0.3413193965}, {-0.0041960863, -0.7034186147, 1.7076147010}}},
        {std::pow(cone[0], 3), std::pow(cone[1], 3), std::pow(cone[2], 3)});
}

constexpr auto encoded_srgb = [](double value) static { return value <= 0.0031308 ? 12.92 * value : (1.055 * std::pow(value, 1.0 / 2.4)) - 0.055; };

auto mix_reference(const shading_mix_input& item) -> std::array<double, 3> {
    const auto from = oklab({double(item.from.x), double(item.from.y), double(item.from.z)});
    const auto to = oklab({double(item.to.x), double(item.to.y), double(item.to.z)});
    const std::complex<double> start{from[1], from[2]};
    const std::complex<double> end{to[1], to[2]};
    const auto amount = double(item.amount);
    const double chroma = std::lerp(std::abs(start), std::abs(end), amount);
    const double share = chroma == 0.0 ? 0.0 : amount * std::abs(end) / chroma;
    const auto rgb = linear_srgb(std::lerp(from[0], to[0], amount), std::polar(chroma, std::arg(start) + (share * std::arg(end * std::conj(start)))));
    return {encoded_srgb(std::max(rgb[0], 0.0)), encoded_srgb(std::max(rgb[1], 0.0)), encoded_srgb(std::max(rgb[2], 0.0))};
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Perceptual mixing turns the hue by its chroma share from gray and near-gray colors", "[gpu][shading][color]") {
    const auto color = [](double lightness, double chroma, double degrees) static {
        const auto rgb = linear_srgb(lightness, std::polar(chroma, degrees * std::numbers::pi / 180.0));
        return std::bit_cast<packed_float4>(std::array{float(rgb[0]), float(rgb[1]), float(rgb[2]), 1.0F});
    };
    constexpr std::array chromas{0.0, 5e-4, 0.06};
    constexpr std::array amounts{0.0F, 0.5F, 1.0F};
    const auto inputs = std::views::indices(chromas.size() * amounts.size()) | std::views::transform([&](std::size_t index) {
        return shading_mix_input{.from = color(0.5, chromas[index / amounts.size()], 30), .to = color(0.7, 0.09, 200), .amount = amounts[index % amounts.size()]};
    }) | std::ranges::to<std::vector>();
    const auto result = probe<std::array<float, 4>>("perceptual_probe", inputs.size(), inputs);
    std::ranges::for_each(std::views::zip(inputs, result), [](const auto& entry) static {
        const auto [input, actual] = entry;
        CAPTURE(input.from.x, input.from.y, input.from.z, input.amount);
        const std::array shown{encoded_srgb(double(actual[0])), encoded_srgb(double(actual[1])), encoded_srgb(double(actual[2]))};
        CHECK_THAT(shown, Catch::Matchers::RangeEquals(mix_reference(input), test::Tolerance{0.5 / 255.0}));
    });
}

}
