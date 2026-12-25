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
#include <map>
#include <ranges>
#include <tuple>
#include <utility>
#include <vector>

#include "catch2/tolerance.hpp"
#include "dispatch.hpp"

extern "C" {
#include "graphics/shading/gradient_noise.h"
#include "graphics/shading/noise.h"
#include "noise.metal"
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

TEST_CASE_METHOD(shading::Probes, "One octave of each terrain is its closed form in the noise beneath it", "[gpu][shading][noise]") {
    const auto [kind, offset, terrain] = GENERATE(table<metal_fractal_code, float, double (*)(double, double)>({{metal_fractal_code_multifractal, 0.25F, [](double level, double lift) static { return 1 + level + lift; }},
        {metal_fractal_code_hetero_terrain, 0.5F, [](double level, double lift) static { return level + lift; }},
        {metal_fractal_code_hybrid_multifractal, 1.5F, [](double level, double lift) static { return level + lift; }},
        {metal_fractal_code_ridged_multifractal, 1.0F, [](double level, double lift) static { return (lift - std::abs(level)) * (lift - std::abs(level)); }}}));
    CAPTURE(kind, offset);
    const auto sampled = [this](metal_perlin_parameters law) {
        const auto inputs = std::views::cartesian_product(std::views::iota(1, 5), std::views::iota(-4, 5)) | std::views::transform([=](const auto& pair) {
            const auto [rank, step] = pair;
            const auto at = float(step);
            return noise_input(rank, metal_noise_basis_code_perlin, single_octave, law, {}, {(0.37F * at) + 0.11F, (-0.53F * at) + 0.29F, (0.71F * at) - 0.43F, (0.19F * at) + 0.61F});
        }) | std::ranges::to<std::vector>();
        return probe<float>("noise_probe", inputs.size(), inputs);
    };
    const auto levels = sampled({.fractal = metal_fractal_code_fbm, .offset = 0, .gain = 0});
    const auto expected = levels | std::views::transform([&](float value) { return terrain((2.0 * double(value)) - 1.0, double(offset)); });
    CHECK_THAT(sampled({.fractal = kind, .offset = offset, .gain = 2}), Catch::Matchers::RangeEquals(expected, test::Tolerance{.absolute = 2e-6, .relative = 2e-6}));
}

TEST_CASE_METHOD(shading::Probes, "Patterns report the slope, mean and variance a pixel holds, and repeat over their period", "[gpu][shading][noise]") {
    constexpr std::array patterns{
        shading_pattern_case_gradient,
        shading_pattern_case_gradient_volume,
        shading_pattern_case_octaves,
        shading_pattern_case_eroded,
        shading_pattern_case_ridged,
        shading_pattern_case_wavelets,
        shading_pattern_case_phasor,
        shading_pattern_case_threshold,
        shading_pattern_case_distance,
        shading_pattern_case_border,
        shading_pattern_case_triangular_border
    };
    constexpr float step = 0x1p-8F;
    constexpr int period = 7;
    const auto pixel = GENERATE(std::array{0.25F, 0.0F, 0.0F, 0.25F}, std::array{0.9F, 0.3F, -0.05F, 0.15F}, std::array{4.0F, 0.0F, 0.0F, 4.0F});
    CAPTURE(pixel);
    const auto points = std::views::indices(4096U) | std::views::transform([](unsigned index) static { return std::array{(float(index % 64U) * 0.79F) - 25.0F, (float(index / 64U) * 0.83F) - 26.0F}; }) | std::ranges::to<std::vector>();
    const auto samples = probe<shading_pattern_sample, patterns>("pattern_probe", points.size(), points, pixel, step, period);
    const auto examined = [&]<shading_pattern_case Pattern> {
        CAPTURE(Pattern);
        const auto values = samples.template values<Pattern>();
        const auto averaged = [&](auto read) { return std::ranges::fold_left(values | std::views::transform(read), 0.0, std::plus{}) / double(values.size()); };
        const auto quantile = [&](auto read, double share) {
            auto sorted = values | std::views::transform(read) | std::ranges::to<std::vector>();
            std::ranges::sort(sorted);
            return sorted[std::size_t(share * double(sorted.size() - 1U))];
        };
        const double steepness = std::sqrt(averaged([](const auto& item) { return std::pow(double(item.slope.x), 2) + std::pow(double(item.slope.y), 2); }));
        CHECK(quantile([](const auto& item) { return std::hypot(double(item.slope.x - item.difference.x), double(item.slope.y - item.difference.y)); }, 0.95) <= 0.02 * steepness);
        CHECK(quantile([](const auto& item) { return std::abs(double(item.tiled - item.shifted)); }, 1.0) <= 1e-3);
        const double mean = averaged([](const auto& item) { return double(item.mean); });
        const double total = averaged([=](const auto& item) { return std::pow(double(item.mean) - mean, 2) + double(item.spread); });
        const double kept = averaged([=](const auto& item) { return std::pow(double(item.value) - mean, 2) + double(item.variance); });
        CHECK(std::abs(averaged([](const auto& item) { return double(item.value); }) - mean) <= 0.15 * std::sqrt(total));
        CHECK(std::abs(kept - total) <= 0.2 * total);
        CHECK(averaged([](const auto& item) { return std::pow(double(item.value - item.mean), 2); }) <= 0.1 * total);
    };
    [&]<std::size_t... At>(std::index_sequence<At...>) { (examined.template operator()<patterns[At]>(), ...); }(std::make_index_sequence<patterns.size()>{});
}

TEST_CASE_METHOD(shading::Probes, "Cells keep one site per identity, unchanged by whole periods", "[gpu][shading][noise]") {
    constexpr int period = 11;
    const auto points = std::views::indices(4096U) | std::views::transform([](unsigned index) static { return std::array{float(index % 64U) * 0.161F, float(index / 64U) * 0.157F}; }) | std::ranges::to<std::vector>();
    const auto cells = probe<shading_cell_sample>("cell_probe", points.size(), points, period);
    std::map<std::uint32_t, packed_float2> sites;
    std::ranges::for_each(cells, [&](const auto& cell) {
        CAPTURE(cell.identity);
        CHECK(cell.identity == cell.shifted);
        const auto& site = sites.try_emplace(cell.identity, cell.site).first->second;
        const auto apart = [](float first, float second) static { return std::abs(std::remainder(double(first) - double(second), double(period))); };
        CHECK(std::max(apart(site.x, cell.site.x), apart(site.y, cell.site.y)) <= 1e-4);
    });
    CHECK(sites.size() >= 100U);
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
