#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_utility.hpp>
#include <simd/geometry.h>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <functional>
#include <limits>
#include <map>
#include <numbers>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/shading/dispatch.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/shading/fields/noise.h"
#include "noise.metal"
}

namespace {

using Catch::Matchers::WithinAbs;

// --- [VALUES] --------------------------------------------------------------------------

constexpr float inf = std::numeric_limits<float>::infinity();

// --- [TYPES] ---------------------------------------------------------------------------

struct Carried {
    double value;
    simd_double2 slope;
    simd_double3 curvature;
    double variance;
    double slope_variance;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr std::array<double (*)(const std::array<double, 3>&), magic_enum::enum_count<shading_dual_case>()> dual_forms{
    [](const std::array<double, 3>& at) static { return at[0] * at[1]; },
    [](const std::array<double, 3>& at) static { return at[1] / at[0]; },
    [](const std::array<double, 3>& at) static { return std::lerp(at[0], at[1], at[2]); },
    [](const std::array<double, 3>& at) static { return at[0] * at[1] + at[2]; },
    [](const std::array<double, 3>& at) static { return std::hypot(at[0], at[1], at[2]); },
    [](const std::array<double, 3>& at) static { return at[0] * at[0]; },
    [](const std::array<double, 3>& at) static { return std::sqrt(at[0]); },
    [](const std::array<double, 3>& at) static { return std::exp(at[0]); },
    [](const std::array<double, 3>& at) static { return std::log(at[0]); },
    [](const std::array<double, 3>& at) static { return std::pow(at[0], 2.5); },
    [](const std::array<double, 3>& at) static { return std::cos(std::numbers::pi * at[2]); },
    [](const std::array<double, 3>& at) static { return std::pow(at[2], 3) * (10 + at[2] * (6 * at[2] - 15)); },
    [](const std::array<double, 3>& at) static { return std::atan2(at[1], at[0]) / (2 * std::numbers::pi); },
    [](const std::array<double, 3>& at) static { return at[0] * at[1]; },
    [](const std::array<double, 3>& at) static { return at[0] * at[1] * at[2]; }
};

auto slope_of(const shading_dual& input) -> simd_double2 { return {double(input.slope.x), double(input.slope.y)}; }

auto carried(double (*form)(const std::array<double, 3>&), std::span<const shading_dual, 3> inputs) -> Carried {
    constexpr double step = 0x1p-12;
    const auto over = [](auto term) static { return term(0UZ) + term(1UZ) + term(2UZ); };
    const auto moved = [&](std::size_t first, double by, std::size_t second, double also) {
        std::array at{double(inputs[0].value), double(inputs[1].value), double(inputs[2].value)};
        at[first] += by;
        at[second] += also;
        return form(at);
    };
    const auto rate = [&](std::size_t a) { return (moved(a, step, a, 0) - moved(a, -step, a, 0)) / (2 * step); };
    const auto bend = [&](std::size_t a, std::size_t b) { return (moved(a, step, b, step) - moved(a, step, b, -step) - moved(a, -step, b, step) + moved(a, -step, b, -step)) / (4 * step * step); };
    const auto turned = [&](std::size_t b) { return over([&](std::size_t a) { return bend(a, b) * slope_of(inputs[a]); }); };
    const auto strayed = [&](std::size_t a) { return over([&](std::size_t b) { return std::pow(bend(a, b), 2) * double(inputs[b].variance); }); };
    return {
        .value = moved(0, 0, 0, 0),
        .slope = over([&](std::size_t a) { return rate(a) * slope_of(inputs[a]); }),
        .curvature = over([&](std::size_t a) {
            const auto& bent = inputs[a].curvature;
            const auto along = slope_of(inputs[a]);
            const auto across = turned(a);
            return rate(a) * simd_double3{double(bent.x), double(bent.y), double(bent.z)} + simd_double3{across.x * along.x, across.x * along.y, across.y * along.y};
        }),
        .variance = over([&](std::size_t a) { return (std::pow(rate(a), 2) + strayed(a) / 2) * double(inputs[a].variance); }),
        .slope_variance = over([&](std::size_t a) { return (std::pow(rate(a), 2) + strayed(a)) * double(inputs[a].slope_variance) + double(inputs[a].variance) * simd_length_squared(turned(a)); })
    };
}

// --- [FIXTURES] ------------------------------------------------------------------------

auto noise_input(int rank, metal_noise_basis_code basis, metal_voronoi_parameters voronoi, std::array<float, 4> point) -> shading_noise_input {
    return {
        .source =
            {.scale_x = 1,
                .scale_y = 1,
                .octaves = {.detail = 0, .roughness = 0.5F, .lacunarity = 2},
                .dimensions = rank,
                .basis = basis,
                .voronoi = voronoi,
                .gabor = {.frequency = 2.25F, .anisotropy = 0.25F, .orientation = 0.6F},
                .wave = {.type = metal_wave_type_code_bands, .profile = metal_wave_profile_code_sine, .detail_scale = 1},
                .shard = {.sharpness = 8, .count = 2}},
        .point = std::bit_cast<packed_float4>(point),
        .field = 0x9E3779B9U
    };
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(shading::Probes, "A pixel wider than the cells of any noise sees its mean", "[native][gpu][shading][noise]") {
    const auto basis = GENERATE(from_range(magic_enum::enum_values<metal_noise_basis_code>()));
    const auto rank = GENERATE(1, 2, 3, 4);
    CAPTURE(basis, rank);
    constexpr std::size_t count = 2048;
    const auto moments = [&](float footprint) {
        const auto inputs = std::views::indices(count) | std::views::transform([&](std::size_t at) {
            const auto coordinate = [at](std::size_t step) { return static_cast<float>(static_cast<double>((at * step) % 1'048'576U) / 256.0) - 2048.0F; };
            auto input = noise_input(rank, basis, {.exponent = 2, .randomness = 1}, {coordinate(7'919), coordinate(5'003), coordinate(3'001), coordinate(1'009)});
            input.footprint = footprint;
            return input;
        }) | std::ranges::to<std::vector>();
        const auto values = probe<float>("noise_probe", inputs.size(), inputs);
        const auto mean = std::ranges::fold_left(values, 0.0, std::plus{}) / double{count};
        const auto apart = [mean](float value) { return std::pow(double(value) - mean, 2); };
        return std::pair{mean, std::sqrt(std::ranges::fold_left(values | std::views::transform(apart), 0.0, std::plus{}) / double{count})};
    };
    const auto [mean, deviation] = moments(0);
    const auto [seen, left] = moments(64);
    REQUIRE(deviation > 0.01);
    CHECK(left < 0.2 * deviation);
    CHECK_THAT(seen, WithinAbs(mean, 0.2 * deviation));
}

TEST_CASE_METHOD(shading::Probes, "Dual operations carry the slope, curvature and lost variance the chain rule gives them", "[gpu][shading][noise]") {
    constexpr std::array middles{1.5F, 0.7F, 0.5F};
    constexpr std::array bilinear{shading_dual_case_product, shading_dual_case_mix, shading_dual_case_ordered, shading_dual_case_square};
    constexpr std::size_t count = 16;
    const auto lost = GENERATE(1e-4F, 0.08F);
    CAPTURE(lost);
    const auto inputs = std::views::indices(count * middles.size()) | std::views::transform([&](std::size_t at) {
        const auto drawn = [at](std::size_t lane, float low, float high) { return std::lerp(low, high, float(std::fmod(double((at * 8U) + lane + 1U) * 0.7548776662466927, 1.0))); };
        return shading_dual{
            .value = middles[at % middles.size()] + drawn(0, -0.25F, 0.25F),
            .slope = {drawn(1, -1, 1), drawn(2, -1, 1)},
            .curvature = {.x = drawn(3, -1, 1), .y = drawn(4, -1, 1), .z = drawn(5, -1, 1)},
            .variance = drawn(6, 0.5F * lost, lost),
            .slope_variance = drawn(7, 0.1F, 0.25F)
        };
    }) | std::ranges::to<std::vector>();
    const auto samples = probe<shading_dual, magic_enum::enum_values<shading_dual_case>()>("dual_probe", count, inputs);
    const auto examined = [&]<shading_dual_case Operation>(magic_enum::enum_constant<Operation>) {
        CAPTURE(Operation);
        const auto found = samples.template values<Operation>();
        constexpr bool sliced = Operation == shading_dual_case_along;
        constexpr std::size_t rank = sliced ? 3 : Operation == shading_dual_case_composed ? 2 : 0;
        std::ranges::for_each(std::views::indices(lost < 1e-3F || std::ranges::contains(bilinear, Operation) ? count : 0U), [&](std::size_t row) {
            const auto given = std::span{inputs}.subspan(row * middles.size()).template first<middles.size()>();
            const auto plain = [](const shading_dual& input) static { return sliced ? shading_dual{.value = input.value, .slope = input.slope} : input; };
            const std::array held{plain(given[0]), plain(given[1]), plain(given[2])};
            const auto want = carried(dual_forms[magic_enum::enum_index<Operation>()], held);
            const auto steepness = std::ranges::fold_left(
                held | std::views::take(rank) | std::views::transform([](const shading_dual& input) static { return simd_length_squared(slope_of(input)) + double(input.slope_variance); }),
                0.0,
                std::plus{});
            const double gained = Operation == shading_dual_case_square ? double(given[0].variance) : 0.0;
            const double variance = want.variance + (rank > 0 ? double(given[2].variance) : 0.0);
            const double slope_variance = want.slope_variance + (rank > 0 ? steepness * double(given[2].slope_variance) / static_cast<double>(rank) : 0.0);
            const double scale = 1.0 + simd_length(want.slope) + simd_length(want.curvature);
            const auto agrees = [](auto actual, auto expected, test::Tolerance tolerance) static { CHECK_THAT(actual, Catch::Matchers::RangeEquals(expected, tolerance)); };
            agrees(std::array{found[row].value, found[row].slope.x, found[row].slope.y}, std::array{want.value + gained, want.slope.x, want.slope.y}, {.absolute = 1e-5 * scale});
            agrees(std::bit_cast<std::array<float, 3>>(found[row].curvature), std::array{want.curvature.x, want.curvature.y, want.curvature.z}, {.absolute = 1e-4 * scale});
            agrees(std::array{found[row].variance, found[row].slope_variance}, std::array{variance, slope_variance}, {.relative = 0.03});
        });
    };
    magic_enum::enum_for_each<shading_dual_case>(examined);
}

TEST_CASE_METHOD(shading::Probes, "Patterns keep the mean, the variance and the energy of their slopes at any distance, and repeat over their period", "[gpu][shading][noise]") {
    constexpr auto patterns = magic_enum::enum_values<shading_pattern_case>();
    constexpr std::array standard{shading_pattern_case_gradient, shading_pattern_case_gradient_volume, shading_pattern_case_fbm, shading_pattern_case_wavelets};
    constexpr float step = 0x1p-11F;
    constexpr int period = 7;
    const auto pixel = GENERATE(std::array{0.25F, 0.0F, 0.0F, 0.25F}, std::array{0.9F, 0.3F, -0.05F, 0.15F}, std::array{4.0F, 0.0F, 0.0F, 4.0F});
    CAPTURE(pixel);
    const auto points = std::views::indices(4096U) | std::views::transform([](unsigned index) static {
        const auto row = index / 64U;
        return std::array{(float(index % 64U) * 0.79F) - 25.0F, (float(row) * 0.83F) - 26.0F};
    }) | std::ranges::to<std::vector>();
    const auto samples = probe<shading_pattern_sample, patterns>("pattern_probe", points.size(), points, pixel, std::array{step}, std::array{period});
    constexpr std::size_t taps = std::size_t{shading_pattern_taps} * shading_pattern_taps;
    const auto drawn = probe<float, patterns>("pattern_taps", points.size() * taps, points, pixel);
    const auto examined = [&]<shading_pattern_case Pattern>(magic_enum::enum_constant<Pattern>) {
        CAPTURE(Pattern);
        const auto values = samples.template values<Pattern>();
        const auto pixels = std::views::indices(points.size()) | std::views::transform([seen = drawn.template values<Pattern>()](std::size_t point) {
            const auto tapped = seen.subspan(point * taps, taps);
            const auto moment = [&](auto power) { return std::ranges::fold_left(tapped | std::views::transform(power), 0.0, std::plus{}) / double(taps); };
            const double mean = moment([](float value) static { return double(value); });
            return std::array{mean, moment([](float value) static { return double(value) * double(value); }) - (mean * mean)};
        }) | std::ranges::to<std::vector>();
        const auto gathered = [&](auto read) {
            return std::ranges::fold_left(std::views::zip_transform([&](const auto& item, const auto& moments) { return read(item, moments[0], moments[1]); }, values, pixels), 0.0, std::plus{})
                   / double(values.size());
        };
        const auto averaged = [&](auto read) { return std::ranges::fold_left(values | std::views::transform(read), 0.0, std::plus{}) / double(values.size()); };
        const auto quantile = [&](auto read, double share) {
            auto sorted = values | std::views::transform(read) | std::ranges::to<std::vector>();
            std::ranges::sort(sorted);
            return sorted[std::size_t(share * double(sorted.size() - 1U))];
        };
        const auto energy = [](const packed_float2& slope) { return std::pow(double(slope.x), 2) + std::pow(double(slope.y), 2); };
        const double steepness = std::sqrt(averaged([&](const auto& item) { return energy(item.slope); }));
        CHECK(quantile([](const auto& item) { return std::hypot(double(item.slope.x - item.difference.x), double(item.slope.y - item.difference.y)); }, 0.95) <= 0.02 * steepness);
        CHECK_THAT(averaged([&](const auto& item) { return energy(item.seen_slope) + double(item.slope_variance); }), Catch::Matchers::WithinRel(steepness * steepness, 0.3));
        CHECK(quantile([](const auto& item) { return std::abs(double(item.tiled - item.shifted)); }, 1.0) <= 1e-3);
        const double mean = gathered([](const auto&, double seen, double) static { return seen; });
        const double total = gathered([=](const auto&, double seen, double spread) { return std::pow(seen - mean, 2) + spread; });
        const double kept = averaged([=](const auto& item) { return std::pow(double(item.value) - mean, 2) + double(item.variance); });
        CHECK(std::abs(averaged([](const auto& item) { return double(item.value); }) - mean) <= 0.15 * std::sqrt(total));
        CHECK(std::abs(kept - total) <= 0.2 * total);
        CHECK((!std::ranges::contains(standard, Pattern) || std::abs(total - 1.0) <= 0.1));
        CHECK(gathered([](const auto& item, double seen, double) static { return std::pow(double(item.value) - seen, 2); })
              <= 0.5 * gathered([](const auto&, double, double spread) static { return spread; }));
    };
    magic_enum::enum_for_each<shading_pattern_case>(examined);
}

TEST_CASE_METHOD(shading::Probes, "Noise meets itself across each side of a tile that lies turned or stretched in its cells", "[gpu][shading][noise]") {
    const auto tile =
        GENERATE(std::array{6.0F, 0.0F, 0.0F, 4.0F}, std::array{4.8F, 3.6F, -2.4F, 3.2F}, std::array{0.0F, 5.0F, -7.0F, 0.0F}, std::array{0.0F, 0.0F, 3.0F, 4.0F}, std::array{5.3F, 0.7F, 0.0F, 0.0F});
    const auto reach = GENERATE(std::array{0.5F, 0.5F}, std::array{1.3F, 0.2F});
    CAPTURE(tile, reach);
    const auto points = std::views::indices(512U) | std::views::transform([](unsigned index) static {
        const auto row = index / 32U;
        return std::array{(float(index % 32U) * 0.37F) - 5.0F, (float(row) * 0.41F) - 3.0F};
    }) | std::ranges::to<std::vector>();
    const auto drawn = probe<packed_float3>("tile_probe", points.size() * 3U, points, tile, reach);
    std::ranges::for_each(drawn | std::views::chunk(3), [](const auto& met) static {
        const auto apart = [&](std::size_t side) { return std::max({std::abs(met[0].x - met[side].x), std::abs(met[0].y - met[side].y), std::abs(met[0].z - met[side].z)}); };
        CHECK(std::max(apart(1), apart(2)) <= 2e-3F);
    });
}

TEST_CASE_METHOD(shading::Probes, "Cells keep one site per identity, unchanged by whole periods", "[gpu][shading][noise]") {
    constexpr int period = 11;
    const auto points = std::views::indices(4096U) | std::views::transform([](unsigned index) static {
        const auto row = index / 64U;
        return std::array{float(index % 64U) * 0.161F, float(row) * 0.157F};
    }) | std::ranges::to<std::vector>();
    const auto cells = probe<shading_cell_sample>("cell_probe", points.size(), points, std::array{period});
    std::map<std::uint32_t, std::array<float, 2>> sites;
    std::ranges::for_each(cells, [&](const auto& cell) {
        CAPTURE(cell.identity);
        CHECK(cell.identity == cell.shifted);
        const auto& [x, y] = sites.try_emplace(cell.identity, std::array{cell.site.x, cell.site.y}).first->second;
        const auto apart = [](float first, float second) static { return std::abs(std::remainder(double(first) - double(second), double(period))); };
        CHECK(std::max(apart(x, cell.site.x), apart(y, cell.site.y)) <= 1e-4);
    });
    CHECK(sites.size() >= 100U);
}

TEST_CASE_METHOD(shading::Probes, "A Boolean model covers the share its law states, drawn or past the budget of visits", "[gpu][shading][noise]") {
    const auto [staggered, share] = GENERATE(table<std::uint32_t, float>({{0U, 0.2F}, {0U, 0.8F}, {0U, 2.0F}, {1U, 0.3F}}));
    const auto pixel = GENERATE(0.0F, 0.125F, 2.0F);
    CAPTURE(staggered, share, pixel);
    const auto points = std::views::indices(16'384U) | std::views::transform([](unsigned index) static {
        const auto row = index / 128U;
        return std::array{(float(index % 128U) * 2.37F) - 150.0F, (float(row) * 2.41F) - 154.0F};
    }) | std::ranges::to<std::vector>();
    const auto covered = probe<float>("boolean_probe", points.size(), points, std::array{share}, std::array{pixel}, std::array{staggered});
    const auto mean = std::ranges::fold_left(covered, 0.0, std::plus{}) / double(covered.size());
    CHECK_THAT(mean, WithinAbs(staggered != 0U ? double(share) : -std::expm1(-double(share)), 0.02));
}

TEST_CASE_METHOD(shading::Probes, "On a square lattice a Voronoi distance is the power mean of its gaps, and 1 at the farthest place", "[native][gpu][shading][noise]") {
    struct Row {
        int rank;
        metal_voronoi_feature_code feature;
        float exponent;
        std::array<float, 4> point;
        double distance;
    };

    constexpr std::array near{-7.2F, 3.1F, 5.4F, -0.3F};
    constexpr std::array rows{
        Row{2, metal_voronoi_feature_code_f1, 0.5F, near, 0.291421},
        Row{2, metal_voronoi_feature_code_f1, 1, near, 0.3},
        Row{2, metal_voronoi_feature_code_f1, 2, near, 0.316228},
        Row{2, metal_voronoi_feature_code_f1, inf, near, 0.4},
        Row{4, metal_voronoi_feature_code_f1, 1, near, 0.5},
        Row{3, metal_voronoi_feature_code_f1, 2, {0.5F, -1.5F, 2.5F, 0}, 1},
        Row{2, metal_voronoi_feature_code_f2, 1, near, 0.45},
        Row{2, metal_voronoi_feature_code_f2, inf, near, 0.8},
        Row{2, metal_voronoi_feature_code_distance_to_edge, 2, near, 0.6},
        Row{2, metal_voronoi_feature_code_n_sphere_radius, 2, near, 0.5}
    };
    const auto inputs = rows | std::views::transform([](const Row& row) static {
        return noise_input(row.rank, metal_noise_basis_code_voronoi, {.feature = row.feature, .exponent = row.exponent, .randomness = 0}, row.point);
    }) | std::ranges::to<std::vector>();
    std::ranges::for_each(std::views::zip(rows, probe<float>("noise_probe", inputs.size(), inputs)), [](const auto& entry) static {
        const auto& [row, actual] = entry;
        CAPTURE(row.rank, row.feature, row.exponent);
        CHECK_THAT(double(actual), WithinAbs(row.distance, 1e-4));
    });
}

}
