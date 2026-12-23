#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <functional>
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

// --- [VALUES] --------------------------------------------------------------------------

constexpr float inf = std::numeric_limits<float>::infinity();
constexpr std::array<float, 4> noise_point{3.625F, -7.3125F, 12.1875F, -0.6875F};
constexpr metal_octaves_parameters single_octave{.detail = 0, .roughness = 0.5F, .lacunarity = 2};

// --- [OPERATIONS] ----------------------------------------------------------------------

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
    const auto feature = item.source.voronoi.feature;
    switch (feature) {
    case metal_voronoi_feature_code_f1:
    case metal_voronoi_feature_code_f2: {
        std::array<double, 2> nearest{};
        std::ranges::partial_sort_copy(std::views::indices(places[rank]) | std::views::transform(power_mean), nearest);
        return feature == metal_voronoi_feature_code_f1 ? nearest.front() / reach : nearest.back() / (2.0 * reach);
    }
    case metal_voronoi_feature_code_distance_to_edge:
        return std::ranges::min(axes | std::views::transform([&point](std::size_t axis) { return 0.5 - std::abs(point[axis] - std::round(point[axis])); })) / reach;
    case metal_voronoi_feature_code_n_sphere_radius:
        return 0.5;
    }
}

// --- [FIXTURES] ------------------------------------------------------------------------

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

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(shading::Probes, "Gradient noise of every rank stays within its declared peak and slope along a line crossing many cells", "[gpu][shading][noise]") {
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
    const auto inputs = std::views::indices(steps) | std::views::transform([rank, &direction](int at) {
        std::array<float, 4> point{};
        std::ranges::transform(noise_point, direction, point.begin(), [distance = float(at) * step](float origin, float toward) { return origin + distance * toward; });
        return noise_input(rank, metal_noise_basis_code_perlin, single_octave, {.fractal = metal_fractal_code_fbm, .offset = 0, .gain = 0}, {}, point);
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

TEST_CASE_METHOD(shading::Probes, "Octaves sampling one point fold each terrain into its closed form in that point's noise", "[gpu][shading][noise]") {
    const auto [kind, fractal_offset, fractal_gain, terrain] = GENERATE(table<metal_fractal_code, float, float, double (*)(double, double, double)>(
        {{metal_fractal_code_fbm, 0.25F, 1.5F, [](double level, double, double) { return 0.5 + (0.5 * level); }},
            {metal_fractal_code_multifractal,
                0.25F,
                1.5F,
                [](double level, double offset, double) {
                    const double signal = level + offset;
                    return (1 + signal) * (1 + (signal / 2)) * (1 + (signal / 8));
                }},
            {metal_fractal_code_hetero_terrain,
                0.5F,
                1.5F,
                [](double level, double offset, double) {
                    const double signal = level + offset;
                    return signal * (1 + (signal / 2)) * (1 + (signal / 8));
                }},
            {metal_fractal_code_hybrid_multifractal,
                1.5F,
                2.0F,
                [](double level, double offset, double gain) {
                    const double signal = level + offset;
                    const double first = std::min(gain * signal, 1.0);
                    const double second = std::min(gain * first * signal / 2, 1.0);
                    return signal + (gain * signal > 0.001 ? (first * signal / 2) + (gain * first * signal / 2 > 0.001 ? second * signal / 8 : 0.0) : 0.0);
                }},
            {metal_fractal_code_ridged_multifractal, 1.0F, 2.0F, [](double level, double offset, double gain) {
                 const double ridge = (offset - std::abs(level)) * (offset - std::abs(level));
                 return ridge + (std::clamp(gain * ridge, 0.0, 1.0) * ridge / 2);
             }}}));
    CAPTURE(kind, fractal_offset, fractal_gain);
    const auto sampled = [this](metal_octaves_parameters octaves, metal_perlin_parameters perlin) {
        const auto inputs =
            std::views::iota(1, 5)
            | std::views::transform([=](int rank) {
                  return std::views::iota(-4, 5) | std::views::transform([=](int step) {
                      const auto at = float(step);
                      return noise_input(rank, metal_noise_basis_code_perlin, octaves, perlin, {}, {(0.37F * at) + 0.11F, (-0.53F * at) + 0.29F, (0.71F * at) - 0.43F, (0.19F * at) + 0.61F});
                  });
              })
            | std::views::join
            | std::ranges::to<std::vector>();
        return probe<float>("noise_probe", inputs.size(), inputs);
    };
    const auto levels = sampled(single_octave, {.fractal = metal_fractal_code_fbm, .offset = 0, .gain = 0})
                        | std::views::transform([](float value) static { return (2.0 * double(value)) - 1.0; })
                        | std::ranges::to<std::vector>();
    const auto terrains = sampled({.detail = 1.5F, .roughness = 0.5F, .lacunarity = 1}, {.fractal = kind, .offset = fractal_offset, .gain = fractal_gain});
    REQUIRE(std::ranges::any_of(levels, [](double level) static { return level < 0; }));
    REQUIRE(std::ranges::any_of(levels, [](double level) static { return level > 0; }));
    CHECK_THAT(terrains,
        Catch::Matchers::RangeEquals(
            levels | std::views::transform([&](double level) { return terrain(level, double(fractal_offset), double(fractal_gain)); }), test::Tolerance{.absolute = 2e-6, .relative = 2e-6}));
}

TEST_CASE_METHOD(shading::Probes, "Unjittered Voronoi distances and cell radii follow the unit lattice", "[gpu][shading][noise]") {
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
