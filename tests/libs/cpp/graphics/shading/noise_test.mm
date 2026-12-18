#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <flat_set>
#include <functional>
#include <iterator>
#include <limits>
#include <ranges>
#include <tuple>
#include <vector>

#include "catch2/tolerance.hpp"
#include "dispatch.hpp"

extern "C" {
#include "graphics/shading/gradient_noise.h"
#include "graphics/shading/noise.h"
}

namespace {

using Catch::Matchers::WithinAbs;
using shading::probe;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr float inf = std::numeric_limits<float>::infinity();
constexpr std::array<float, 4> noise_point{3.625F, -7.3125F, 12.1875F, -0.6875F};
constexpr metal_octaves_parameters single_octave{.detail = 0, .roughness = 0.5F, .lacunarity = 2};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto noise_input =
    [](int rank, metal_noise_basis_code basis, metal_octaves_parameters octaves, metal_perlin_parameters perlin, metal_voronoi_parameters voronoi, std::array<float, 4> point) static {
        return shading_noise_input{
            .source =
                {.scale_x = 1,
                    .scale_y = 1,
                    .drift_x = 0,
                    .drift_y = 0,
                    .evolution = 0,
                    .octaves = octaves,
                    .distortion = 0,
                    .dimensions = rank,
                    .basis = basis,
                    .perlin = perlin,
                    .voronoi = voronoi,
                    .gabor = {.frequency = 2.25F, .anisotropy = 0.25F, .orientation = 0.6F},
                    .magic = {.depth = 1},
                    .wave = {.type = metal_wave_type_code_bands, .profile = metal_wave_profile_code_sine, .phase = 0, .detail_scale = 1}},
            .point = std::bit_cast<packed_float4>(point),
            .field = 0x9E3779B9U
        };
    };

auto unjittered_voronoi(const shading_noise_input& item) -> double {
    constexpr std::array places{1UZ, 3UZ, 9UZ, 27UZ, 81UZ};
    const auto rank = std::size_t(item.source.dimensions);
    const auto exponent = double(item.source.voronoi.exponent);
    const double reach = 0.5 + (0.5 * double(item.source.voronoi.randomness));
    const std::array point{double(item.point.x), double(item.point.y), double(item.point.z), double(item.point.w)};
    const auto axes = std::views::indices(rank);
    const auto power_mean = [&](std::size_t neighbor) {
        const auto gaps = axes | std::views::transform([&](std::size_t axis) { return std::abs(std::floor(point[axis]) + double(int((neighbor / places[axis]) % 3U) - 1) - point[axis]); });
        return std::isinf(exponent)
                   ? std::ranges::max(gaps)
                   : std::pow(std::ranges::fold_left(gaps | std::views::transform([exponent](double gap) { return std::pow(gap, exponent); }), 0.0, std::plus{}) / double(rank), 1.0 / exponent);
    };
    const auto nearest = std::views::indices(places[rank]) | std::views::transform(power_mean) | std::ranges::to<std::flat_multiset<double>>();
    const double bisector = std::ranges::min(axes | std::views::transform([&point](std::size_t axis) { return 0.5 - std::abs(point[axis] - std::round(point[axis])); }));
    switch (item.source.voronoi.feature) {
    case metal_voronoi_feature_code_f1:
        return *nearest.begin() / reach;
    case metal_voronoi_feature_code_f2:
        return *std::next(nearest.begin()) / (2.0 * reach);
    case metal_voronoi_feature_code_distance_to_edge:
        return bisector / reach;
    case metal_voronoi_feature_code_n_sphere_radius:
        return 0.5;
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Gradient noise of every rank stays within its declared peak and slope along a line crossing many cells", "[gpu][shading][noise]") {
    constexpr int steps = 4096;
    constexpr float step = 0x1p-8F;
    constexpr std::array direction{1.0F, 0.75F, 0.5F, 0.25F};
    constexpr double steepest_fade = 15.0 / 8.0;
    const std::array peaks{
        metal_gradient_scale_one * metal_largest_slope_one,
        metal_gradient_scale_two * metal_largest_slope_two,
        metal_gradient_scale_three * metal_largest_slope_three,
        metal_gradient_scale_four * metal_largest_slope_four
    };
    const auto rank = GENERATE(1, 2, 3, 4);
    CAPTURE(rank);
    const auto along = [&direction](int at) {
        return std::apply([at](auto... toward) { return std::apply([&](auto... point) { return std::array{(point + (float(at) * step * toward))...}; }, noise_point); }, direction);
    };
    const auto inputs = std::views::indices(steps) | std::views::transform([rank, along](int at) {
        return noise_input(rank, metal_noise_basis_code_perlin, single_octave, {.fractal = metal_fractal_code_fbm, .offset = 0, .gain = 0}, {}, along(at));
    }) | std::ranges::to<std::vector>();
    const auto levels = probe<float>("noise_probe", inputs.size(), inputs) | std::views::transform([](float value) static { return (2.0 * double(value)) - 1.0; }) | std::ranges::to<std::vector>();
    const auto peak = double(peaks[std::size_t(rank) - 1U]);
    const double travel = double(step) * std::ranges::fold_left(direction | std::views::take(rank), 0.0, std::plus{});
    const auto [lowest, highest] = std::ranges::minmax(levels);
    const double widest = std::ranges::max(levels | std::views::pairwise_transform([](double from, double to) static { return std::abs(to - from); }));
    CHECK(std::max(-lowest, highest) <= peak + 1e-6);
    CHECK(widest <= (peak * (1.0 + (2.0 * steepest_fade)) * travel) + 1e-6);
    CHECK(highest - lowest >= peak / 8.0);
}

TEST_CASE("At lattice points the terrain depends only on offset and fractional octave weight", "[gpu][shading][noise]") {
    const auto [kind, offset, expected] = GENERATE(table<metal_fractal_code, float, double>(
        {{metal_fractal_code_fbm, 0, 0.5},
            {metal_fractal_code_multifractal, 0, 1.0},
            {metal_fractal_code_hetero_terrain, 0.5F, 0.5 * 1.25 * 1.0625},
            {metal_fractal_code_hybrid_multifractal, 0.5F, 0.5 + 0.125 + 0.125 * 0.0625},
            {metal_fractal_code_ridged_multifractal, 0.5F, 0.25 + 0.5 * 0.25 * 0.25}}));
    CAPTURE(kind, offset);
    const auto inputs = std::views::iota(1, 5)
                        | std::views::transform([&](int rank) {
                              return std::views::iota(-4, 5) | std::views::transform([&, rank](int x) {
                                  return noise_input(rank,
                                      metal_noise_basis_code_perlin,
                                      {.detail = 1.5F, .roughness = 0.5F, .lacunarity = 2},
                                      {.fractal = kind, .offset = offset, .gain = 1},
                                      {},
                                      {float(x), float(1 - x), float(2 * x), float(x - 3)});
                              });
                          })
                        | std::views::join
                        | std::ranges::to<std::vector>();
    const auto result = probe<float>("noise_probe", inputs.size(), inputs);
    CHECK_THAT(result, Catch::Matchers::RangeEquals(std::views::repeat(expected, inputs.size()), test::Tolerance{1e-6}));
}

TEST_CASE("Unjittered Voronoi distances and cell radii follow the unit lattice", "[gpu][shading][noise]") {
    constexpr std::array features{metal_voronoi_feature_code_f1, metal_voronoi_feature_code_f2};
    constexpr std::array boundaries{metal_voronoi_feature_code_distance_to_edge, metal_voronoi_feature_code_n_sphere_radius};
    constexpr std::array powers{0.5F, 1.0F, 2.0F, 3.0F, inf};
    constexpr std::array ranks{2, 3, 4};
    constexpr auto stride = features.size() * powers.size();
    const auto cells = std::views::indices(ranks.size() * stride)
                       | std::views::transform([&](std::size_t index) { return std::tuple{ranks[index / stride], features[index / powers.size() % features.size()], powers[index % powers.size()]}; });
    const auto edges = std::views::indices(ranks.size() * boundaries.size())
                       | std::views::transform([&](std::size_t index) { return std::tuple{ranks[index / boundaries.size()], boundaries[index % boundaries.size()], 2.0F}; });
    const auto inputs = std::views::concat(cells, edges) | std::views::transform([](const auto& row) static {
        const auto [rank, feature, exponent] = row;
        return noise_input(
            rank, metal_noise_basis_code_voronoi, single_octave, {}, {.feature = feature, .exponent = exponent, .randomness = 0, .smoothness = 0}, {-2.6875F, 5.1875F, 0.40625F, -0.0625F});
    }) | std::ranges::to<std::vector>();
    const auto result = probe<float>("noise_probe", inputs.size(), inputs);
    std::ranges::for_each(std::views::zip(inputs, result), [](const auto& entry) static {
        const auto [input, actual] = entry;
        CAPTURE(input.source.dimensions, input.source.voronoi.feature, input.source.voronoi.exponent);
        CHECK_THAT(double(actual), WithinAbs(unjittered_voronoi(input), 1e-4));
    });
}

}
