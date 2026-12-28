#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <numbers>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "metal/compute_harness.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/camera/aperture.h"
}

namespace imaging {

namespace {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;

// --- [FIXTURES] ------------------------------------------------------------------------

template <test::metal::Readback Output>
auto probed(const test::metal::Compute_harness& gpu, std::string entry, std::size_t count, std::vector<test::metal::Texture_binding> textures, const auto&... inputs) -> std::vector<Output> {
    const auto output = test::metal::checked(gpu.buffer(count * sizeof(Output)));
    const std::array buffers{output, test::metal::checked(gpu.upload(inputs))...};
    const auto bind = [](NSUInteger index, id<MTLBuffer> buffer) static { return test::metal::Buffer_binding{.index = index, .buffer = buffer}; };
    const std::array steps{test::metal::Step{test::metal::Dispatch{
        .entry = std::move(entry),
        .grid = MTLSizeMake(count, 1U, 1U),
        .buffers = std::views::zip_transform(bind, std::views::indices(buffers.size()), buffers) | std::ranges::to<std::vector>(),
        .textures = std::move(textures)
    }}};
    return test::metal::checked(gpu.run(steps).and_then([&](const auto&) { return gpu.read<Output>(output); }));
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Iris mass sums to the area of the opening, and drawn points fall in each box by its mass", "[gpu][iris]") {
    constexpr auto shaped = [](int blades, float roundness, float obstruction, float squeeze) static {
        return metal_iris_parameters{.blades = blades, .rotation = 0.23F, .roundness = roundness, .obstruction = obstruction, .squeeze = squeeze, .circumradius = 1};
    };
    constexpr auto strayed = [](metal_iris_parameters iris, std::uint32_t seed) static {
        iris.skew = 0.03F;
        iris.play = 0.03F;
        iris.seed = seed;
        return iris;
    };
    constexpr std::array irises{
        shaped(5, 0, 0, 1),
        shaped(6, 0, 0.3F, 1.5F),
        shaped(7, 1, 0.4F, 2),
        shaped(5, 0.5F, 0.2F, 1.3F),
        shaped(5, 1, 0, 1),
        shaped(5, 1, 1, 1),
        shaped(5, 0, 0, 1),
        shaped(11, -0.5F, 0, 1),
        shaped(5, -1, 0.3F, 1.5F),
        strayed(shaped(10, 0, 0, 1), 3U),
        strayed(shaped(9, 0.7F, 0.2F, 1.3F), 7U),
        strayed(shaped(11, -0.5F, 0, 1), 11U)
    };
    constexpr std::array<float, irises.size()> radii{2.5F, 2.5F, 2.5F, 2.5F, 2.5F, 2.5F, 0, 2.5F, 2.5F, 2.5F, 2.5F, 2.5F};
    constexpr auto boxes = [] static {
        constexpr auto side = 16UZ;
        constexpr float half = static_cast<float>(side) * 0.5F;
        std::array<std::array<float, 4>, side * side> cells{};
        std::ranges::transform(std::views::indices(cells.size()), cells.begin(), [](std::size_t index) static {
            const auto column = index / side;
            const auto row = index % side;
            const float left = 0.5F * (static_cast<float>(column) - half);
            const float top = 0.5F * (static_cast<float>(row) - half);
            return std::array{left, top, left + 0.5F, top + 0.5F};
        });
        return cells;
    }();
    constexpr std::array<std::array<float, 4>, 8> rule{
        {{-0.960289856F, 0.101228536F},
            {-0.796666477F, 0.222381034F},
            {-0.525532410F, 0.313706646F},
            {-0.183434642F, 0.362683783F},
            {0.183434642F, 0.362683783F},
            {0.525532410F, 0.313706646F},
            {0.796666477F, 0.222381034F},
            {0.960289856F, 0.101228536F}}
    };
    const auto gpu = test::metal::checked(test::metal::Compute_harness::open());
    const auto nodes = test::metal::checked(gpu.texture(MTLSizeMake(rule.size(), 1U, 1U), MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead, std::as_bytes(std::span{rule})));
    const auto masses =
        probed<float>(gpu, "iris_mass_probe", irises.size() * boxes.size(), {{.index = 0U, .texture = nodes}}, irises, radii, boxes, std::array{static_cast<std::uint32_t>(boxes.size())});
    const auto areas = probed<float>(gpu, "iris_area_probe", irises.size(), {}, irises);
    constexpr std::uint32_t side = 256;
    constexpr auto draws = std::size_t{side} * side;
    const auto points = probed<std::array<float, 2>>(gpu, "iris_point_probe", irises.size() * draws, {}, irises, std::array{side});
    std::ranges::for_each(std::views::indices(irises.size()), [&](std::size_t index) {
        const auto iris = irises[index];
        const auto radius = double(radii[index]);
        CAPTURE(iris.blades, iris.roundness, iris.obstruction, iris.squeeze, iris.seed, radius);
        const auto result = std::span{masses}.subspan(index * boxes.size(), boxes.size());
        const double polygon = 0.5 * iris.blades * std::sin(2 * std::numbers::pi / iris.blades);
        const auto curvature = double(iris.roundness);
        const double half_chord = curvature * std::sin(std::numbers::pi / iris.blades);
        const double segment = std::abs(curvature) > 0 ? (std::asin(half_chord) - (half_chord * std::sqrt(1 - (half_chord * half_chord)))) / (curvature * curvature) : 0;
        const double unsqueezed = polygon + (iris.blades * segment);
        const auto obstruction = double(iris.obstruction);
        const double even = unsqueezed * radius * radius * (1.0 - obstruction * obstruction) / double(iris.squeeze);
        const bool strays = iris.play > 0.0F;
        const auto whole = std::ranges::fold_left(result, 0.0, std::plus{});
        CHECK_THAT(whole, WithinAbs(strays ? whole : even, 0.025));
        CHECK_THAT(double{areas[index]} * radius * radius, WithinRel(whole, 0.005) || WithinAbs(whole, 1e-6));
        const double expected = strays ? whole : even;
        std::vector<double> drawn(boxes.size());
        std::ranges::for_each(std::span{points}.subspan(index * draws, draws), [&](const std::array<float, 2>& point) {
            const auto cell = [radius](float at) { return static_cast<std::size_t>(std::clamp(std::floor(double(at) * radius * 2) + 8, 0.0, 15.0)); };
            drawn[(cell(point[0]) * 16U) + cell(point[1])] += expected / static_cast<double>(draws);
        });
        const double box_perimeter = 2;
        const double stratum = std::sqrt(expected) / side;
        CHECK_THAT(result, Catch::Matchers::RangeEquals(drawn, test::Tolerance{.absolute = box_perimeter * stratum + 1e-6}));
    });
}

TEST_CASE("An opening takes its shape and turn from the stops measured on its lens, and keeps its area", "[iris]") {
    const imaging_iris_closing closing{.stops = {{.f_number = 2.0F}, {.f_number = 4.0F, .roundness = -0.4F, .turn = 0.2F}, {.f_number = 8.0F, .roundness = 0.6F, .turn = 0.5F}}, .count = 3};
    const auto [f_number, roundness, turn] =
        GENERATE(table<float, double, double>({{1.4F, 0.0, 0.0}, {2.0F, 0.0, 0.0}, {2.828427F, -0.2, 0.1}, {4.0F, -0.4, 0.2}, {6.727171F, 0.35, 0.425}, {8.0F, 0.6, 0.5}, {22.0F, 0.6, 0.5}}));
    const auto blades = GENERATE(5, 10, 15);
    CAPTURE(f_number, blades);
    const auto iris = imaging_iris_closed({.blades = blades, .rotation = 0.3F, .roundness = 0.9F, .squeeze = 1.0F, .circumradius = 1.0F, .seed = 3U}, closing, f_number);
    CHECK_THAT(double{iris.roundness}, WithinAbs(roundness, 1e-5));
    CHECK_THAT(double{iris.rotation}, WithinAbs(0.3 + turn, 1e-5));
    CHECK(iris.seed == 3U);
    const double chord = 2.0 * std::sin(std::numbers::pi / blades);
    const double arc = 2.0 * std::asin(0.5 * roundness * chord);
    const double segment = std::abs(roundness) > 0.0 ? 0.5 * (arc - std::sin(arc)) / (roundness * roundness) : 0.0;
    const double unit_area = blades * (0.5 * std::sin(2.0 * std::numbers::pi / blades) + segment);
    CHECK_THAT(unit_area * double{iris.circumradius} * double{iris.circumradius}, WithinRel(std::numbers::pi, 1e-5));
}

}
