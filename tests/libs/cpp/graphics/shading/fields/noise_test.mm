#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_utility.hpp>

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
constexpr metal_octaves_parameters single_octave{.detail = 0, .roughness = 0.5F, .lacunarity = 2, .damping = 0, .advection = 0, .turn = 0};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto unjittered_voronoi(const shading_noise_input& item) -> double {
    constexpr std::array places{1UZ, 3UZ, 9UZ, 27UZ, 81UZ};
    const auto rank =
        std::size_t(std::ranges::count_if(std::array{item.noise.wavelength.x, item.noise.wavelength.y, item.noise.wavelength.z, item.noise.evolution}, [](float rate) static { return rate > 0; }));
    const auto exponent = double(item.noise.voronoi.exponent);
    const double reach = 0.5 + (0.5 * double(item.noise.voronoi.randomness));
    const std::array point{double(item.point.x), double(item.point.y), double(item.point.z), double(item.point.w)};
    const auto axes = std::views::indices(rank);
    const auto power_mean = [&](std::size_t neighbor) {
        const auto gaps = axes | std::views::transform([&](std::size_t axis) { return std::abs(std::floor(point[axis]) + double(int((neighbor / places[axis]) % 3U) - 1) - point[axis]); });
        return std::isinf(exponent)
                   ? std::ranges::max(gaps)
                   : std::pow(std::ranges::fold_left(gaps | std::views::transform([exponent](double gap) { return std::pow(gap, exponent); }), 0.0, std::plus{}) / double(rank), 1.0 / exponent);
    };
    const auto feature = item.noise.voronoi.feature;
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

struct Realised {
    std::array<double, 3> at;
    std::array<double, 3> straight;
    std::array<double, 3> start;
    std::array<double, 3> center;
    std::array<double, 3> sign;
    double level;
    double steepness;

    auto wandered(const std::array<double, 3>& place, const std::array<double, 3>& origin, std::size_t rank) const -> double {
        const auto drift = std::views::indices(rank) | std::views::transform([&](std::size_t axis) { return sign[axis] * (place[axis] - origin[axis]); });
        return level + (std::sqrt(steepness / double(rank)) * std::ranges::fold_left(drift, 0.0, std::plus{}));
    }
};

constexpr std::array<double (*)(const Realised&), magic_enum::enum_count<shading_dual_case>()> dual_forms{
    [](const Realised& on) static { return on.at[0] * on.at[1]; },
    [](const Realised& on) static { return on.at[1] / on.at[0]; },
    [](const Realised& on) static { return std::lerp(on.at[0], on.at[1], on.at[2]); },
    [](const Realised& on) static { return (on.at[0] * on.at[1]) + on.at[2]; },
    [](const Realised& on) static { return std::hypot(on.at[0], on.at[1], on.at[2]); },
    [](const Realised& on) static { return on.at[0] * on.at[0]; },
    [](const Realised& on) static { return std::sqrt(on.at[0]); },
    [](const Realised& on) static { return std::exp(on.at[0]); },
    [](const Realised& on) static { return std::log(on.at[0]); },
    [](const Realised& on) static { return std::pow(on.at[0], 2.5); },
    [](const Realised& on) static { return std::cos(std::numbers::pi * on.at[2]); },
    [](const Realised& on) static { return std::pow(on.at[2], 3) * (10.0 + (on.at[2] * ((6.0 * on.at[2]) - 15.0))); },
    [](const Realised& on) static { return std::atan2(on.at[1], on.at[0]) / (2.0 * std::numbers::pi); },
    [](const Realised& on) static { return (on.at[0] * on.at[1]) + on.wandered(on.at, on.start, 2); },
    [](const Realised& on) static { return (on.straight[0] * on.straight[1] * on.straight[2]) + on.wandered(on.straight, on.center, 3); },
};

auto differentiated(const std::invocable<const Realised&> auto& form, std::span<const shading_dual, 3> inputs) -> std::array<double, 8> {
    constexpr double reach = 0x1p-12;
    constexpr std::array heading{0.6, 0.8};
    constexpr std::array nodes{-std::numbers::sqrt3, 0.0, std::numbers::sqrt3};
    constexpr std::array weights{1.0 / 6.0, 2.0 / 3.0, 1.0 / 6.0};
    constexpr std::array places{1U, 3U, 9U};
    constexpr unsigned levels = 27U;
    constexpr unsigned draws = levels << 6U;
    const auto node = [=](unsigned draw, std::size_t axis) { return std::size_t(draw % levels / places[axis] % 3U); };
    const auto sign = [=](unsigned draw, std::size_t bit) { return ((draw / levels >> bit) & 1U) != 0U ? 1.0 : -1.0; };
    const auto level = [&](double share, unsigned draw, double x, double y) {
        const auto across = [&](auto read) { return std::array{read(0UZ), read(1UZ), read(2UZ)}; };
        const auto placed = [&](std::size_t axis, double lost, double steep, double bent, double along) {
            const auto& input = inputs[axis];
            const double rise = steep * sign(draw, axis) * std::sqrt(double(input.slope_variance));
            return double(input.value) + (lost * nodes[node(draw, axis)] * std::sqrt(double(input.variance))) + ((double(input.slope.x) + (rise * heading[0])) * x * along)
                   + ((double(input.slope.y) + (rise * heading[1])) * y * along)
                   + (bent * ((0.5 * double(input.curvature.x) * x * x) + (double(input.curvature.y) * x * y) + (0.5 * double(input.curvature.z) * y * y)));
        };
        return form(Realised{
            .at = across([&](std::size_t axis) { return placed(axis, share, share, 1.0, 1.0); }),
            .straight = across([&](std::size_t axis) { return placed(axis, 0.0, 0.0, 0.0, 1.0); }),
            .start = across([&](std::size_t axis) { return placed(axis, share, 0.0, 0.0, 0.0); }),
            .center = across([&](std::size_t axis) { return double(inputs[axis].value); }),
            .sign = across([&](std::size_t axis) { return sign(draw, axis + 3U); }),
            .level = share * nodes[node(draw, 2U)] * std::sqrt(double(inputs[2].variance)),
            .steepness = share * double(inputs[2].slope_variance)
        });
    };
    const auto sloped = [&](double share, unsigned draw) {
        return std::array{(level(share, draw, reach, 0.0) - level(share, draw, -reach, 0.0)) / (2.0 * reach), (level(share, draw, 0.0, reach) - level(share, draw, 0.0, -reach)) / (2.0 * reach)};
    };
    const auto spread = [&](auto read) {
        const auto averaged = [&](auto power) {
            const auto weighted = [&](unsigned draw) { return power(read(draw)) * weights[node(draw, 0U)] * weights[node(draw, 1U)] * weights[node(draw, 2U)] * double(levels) / double(draws); };
            return std::ranges::fold_left(std::views::indices(draws) | std::views::transform(weighted), 0.0, std::plus{});
        };
        const double mean = averaged(std::identity{});
        return averaged([mean](double value) { return (value - mean) * (value - mean); });
    };
    const auto kept = [&](double x, double y) { return level(0.0, 0U, x, y); };
    const double value = kept(0.0, 0.0);
    const auto slope = sloped(0.0, 0U);
    return {
        value,
        slope[0],
        slope[1],
        (kept(reach, 0.0) - (2.0 * value) + kept(-reach, 0.0)) / (reach * reach),
        (kept(reach, reach) - kept(reach, -reach) - kept(-reach, reach) + kept(-reach, -reach)) / (4.0 * reach * reach),
        (kept(0.0, reach) - (2.0 * value) + kept(0.0, -reach)) / (reach * reach),
        spread([&](unsigned draw) { return level(1.0, draw, 0.0, 0.0); }),
        spread([&](unsigned draw) { return sloped(1.0, draw)[0]; }) + spread([&](unsigned draw) { return sloped(1.0, draw)[1]; })
    };
}

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto noise_input =
    [](int rank, metal_noise_basis_code basis, metal_octaves_parameters octaves, metal_perlin_parameters perlin, metal_voronoi_parameters voronoi, std::array<float, 4> point) static {
        return shading_noise_input{
            .noise =
                {.place = {},
                    .wavelength = {.x = 1, .y = rank > 1 ? 1.0F : 0.0F, .z = rank > 2 ? 1.0F : 0.0F},
                    .drift = {},
                    .evolution = rank > 3 ? 1.0F : 0.0F,
                    .period = 0,
                    .clock = 0,
                    .seed = 0x9E3779B9U,
                    .distortion = 0,
                    .stages = 0,
                    .basis = basis,
                    .octaves = octaves,
                    .perlin = perlin,
                    .voronoi = voronoi,
                    .drawn = 0,
                    .gabor = {.frequency = 2.25F, .anisotropy = 0.25F, .orientation = 0.6F},
                    .impulses = 8,
                    .magic = {.depth = 1},
                    .wave = {.type = metal_wave_type_code_bands, .profile = metal_wave_profile_code_sine, .phase = 0, .detail_scale = 1},
                    .shard = {.sharpness = 8, .count = 2}},
            .point = std::bit_cast<packed_float4>(point),
            .footprint = 0
        };
    };

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(shading::Probes, "Scale and drift move every pattern, and a pixel wider than its cells sees its mean", "[native][gpu][shading][noise]") {
    const auto basis = GENERATE(from_range(magic_enum::enum_values<metal_noise_basis_code>()));
    const auto rank = GENERATE(1, 2, 3, 4);
    CAPTURE(basis, rank);
    constexpr std::size_t count = 2048;
    const auto placed = [=](std::size_t at) {
        const auto coordinate = [at](std::size_t step) { return static_cast<float>(static_cast<double>((at * step) % 1'048'576U) / 256.0) - 2048.0F; };
        return std::array{coordinate(7'919), coordinate(5'003), coordinate(3'001), coordinate(1'009)};
    };
    const auto sampled = [&](float scale, float drift, float footprint) {
        const auto inputs = std::views::indices(count) | std::views::transform([&](std::size_t at) {
            const auto [x, y, z, w] = placed(at);
            auto input = noise_input(
                rank, basis, single_octave, {}, {.feature = metal_voronoi_feature_code_f1, .exponent = 2, .randomness = 1, .smoothness = 0}, {(x * scale) + drift, (y * scale) - drift, z * scale, w});
            input.noise.wavelength = {.x = scale * input.noise.wavelength.x, .y = scale * input.noise.wavelength.y, .z = scale * input.noise.wavelength.z};
            input.noise.place.origin = {.x = drift, .y = -drift, .z = 0};
            input.noise.magic.depth = 0;
            input.footprint = footprint;
            return input;
        }) | std::ranges::to<std::vector>();
        return probe<float>("noise_probe", inputs.size(), inputs);
    };
    const auto moments = [](const std::vector<float>& values) static {
        const auto mean = std::ranges::fold_left(values, 0.0, std::plus{}) / static_cast<double>(count);
        return std::pair{
            mean, std::sqrt(std::ranges::fold_left(values | std::views::transform([mean](float value) { return std::pow(double(value) - mean, 2); }), 0.0, std::plus{}) / static_cast<double>(count))
        };
    };
    const auto still = sampled(1, 0, 0);
    CHECK_THAT(sampled(2, 4, 0), Catch::Matchers::RangeEquals(still, test::Tolerance{1e-5}));
    const auto [mean, deviation] = moments(still);
    const auto [seen, left] = moments(sampled(1, 0, 64));
    REQUIRE(deviation > 0.01);
    CHECK(left < 0.2 * deviation);
    CHECK_THAT(seen, WithinAbs(mean, 0.2 * deviation));
}

TEST_CASE_METHOD(shading::Probes, "One octave of each terrain is its closed form in the noise beneath it", "[native][gpu][shading][noise]") {
    const auto [kind, offset, terrain] = GENERATE(table<metal_fractal_code, float, double (*)(double, double)>(
        {{metal_fractal_code_multifractal, 0.25F, [](double level, double lift) static { return 1 + level + lift; }},
            {metal_fractal_code_hetero_terrain, 0.5F, [](double level, double lift) static { return level + lift; }},
            {metal_fractal_code_hybrid_multifractal, 1.5F, [](double level, double lift) static { return level + lift; }},
            {metal_fractal_code_ridged_multifractal, 1.0F, [](double level, double lift) static { return (lift - std::abs(level)) * (lift - std::abs(level)); }},
            {metal_fractal_code_turbulence, 0.0F, [](double level, double) static { return std::abs(level); }}}));
    CAPTURE(kind, offset);
    const auto sampled = [this](metal_perlin_parameters law) {
        const auto inputs = shading::crossed(
            [=](int rank, int step) {
                const auto at = float(step);
                return noise_input(rank, metal_noise_basis_code_perlin, single_octave, law, {}, {(0.37F * at) + 0.11F, (-0.53F * at) + 0.29F, (0.71F * at) - 0.43F, (0.19F * at) + 0.61F});
            },
            std::views::iota(1, 5),
            std::views::iota(-4, 5));
        return probe<float>("noise_probe", inputs.size(), inputs);
    };
    const auto levels = sampled({.fractal = metal_fractal_code_fbm, .offset = 0, .gain = 0});
    constexpr double swing = 0.14;
    const auto expected = levels | std::views::transform([&](float value) { return 0.5 + (swing * terrain((double(value) - 0.5) / swing, double(offset))); });
    CHECK_THAT(sampled({.fractal = kind, .offset = offset, .gain = 2}), Catch::Matchers::RangeEquals(expected, test::Tolerance{.absolute = 2e-6, .relative = 2e-6}));
}

TEST_CASE_METHOD(shading::Probes, "Dual operations carry the slope, curvature and lost variance their inputs realise", "[gpu][shading][noise]") {
    constexpr auto operations = magic_enum::enum_values<shading_dual_case>();
    constexpr std::array middles{1.5F, 0.7F, 0.5F};
    constexpr std::array bilinear{shading_dual_case_product, shading_dual_case_mix, shading_dual_case_ordered, shading_dual_case_square};
    constexpr std::size_t count = 16;
    const auto lost = GENERATE(1e-4F, 0.08F);
    CAPTURE(lost);
    const auto inputs = std::views::indices(count * middles.size()) | std::views::transform([&](std::size_t at) {
        const auto drawn = [at](std::size_t lane, float low, float high) { return std::lerp(low, high, float(std::fmod(double((at * 8U) + lane + 1U) * 0.7548776662466927, 1.0))); };
        const float middle = middles[at % middles.size()];
        return shading_dual{
            .value = middle + drawn(0, -0.25F, 0.25F),
            .slope = {drawn(1, -1, 1), drawn(2, -1, 1)},
            .curvature = {.x = drawn(3, -1, 1), .y = drawn(4, -1, 1), .z = drawn(5, -1, 1)},
            .variance = drawn(6, 0.5F * lost, lost),
            .slope_variance = drawn(7, 0.1F, 0.25F)
        };
    }) | std::ranges::to<std::vector>();
    const auto samples = probe<shading_dual, operations>("dual_probe", count, inputs);
    const auto examined = [&]<shading_dual_case Operation>(magic_enum::enum_constant<Operation>) {
        CAPTURE(Operation);
        const auto found = samples.template values<Operation>();
        std::ranges::for_each(std::views::indices(lost < 1e-3F || std::ranges::contains(bilinear, Operation) ? count : 0U), [&](std::size_t row) {
            const auto given = std::span{inputs}.subspan(row * middles.size()).template first<middles.size()>();
            const auto [value, x, y, xx, xy, yy, variance, slope_variance] = differentiated(dual_forms[magic_enum::enum_index<Operation>()], given);
            const double gained = Operation == shading_dual_case_square ? double(given[0].variance) : 0.0;
            const double scale = 1.0 + std::hypot(x, y) + std::hypot(xx, xy, yy);
            const auto agrees = [](auto actual, auto expected, test::Tolerance tolerance) static { CHECK_THAT(actual, Catch::Matchers::RangeEquals(expected, tolerance)); };
            agrees(std::array{found[row].value, found[row].slope.x, found[row].slope.y}, std::array{value + gained, x, y}, {.absolute = 1e-5 * scale});
            agrees(std::array{found[row].curvature.x, found[row].curvature.y, found[row].curvature.z}, std::array{xx, xy, yy}, {.absolute = 1e-4 * scale});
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

TEST_CASE_METHOD(shading::Probes, "Unjittered Voronoi distances and cell radii follow the unit lattice", "[native][gpu][shading][noise]") {
    constexpr std::array features{metal_voronoi_feature_code_f1, metal_voronoi_feature_code_f2};
    constexpr std::array boundaries{metal_voronoi_feature_code_distance_to_edge, metal_voronoi_feature_code_n_sphere_radius};
    constexpr std::array powers{0.5F, 1.0F, 2.0F, 3.0F, inf};
    constexpr std::array ranks{2, 3, 4};
    const auto lattice = [](int rank, metal_voronoi_feature_code feature, float exponent) static {
        return noise_input(
            rank, metal_noise_basis_code_voronoi, single_octave, {}, {.feature = feature, .exponent = exponent, .randomness = 0, .smoothness = 0}, {-2.6875F, 5.1875F, 0.40625F, -0.0625F});
    };
    const auto inputs = std::views::concat(shading::crossed(lattice, ranks, features, powers), shading::crossed(lattice, ranks, boundaries, std::array{2.0F})) | std::ranges::to<std::vector>();
    const auto result = probe<float>("noise_probe", inputs.size(), inputs);
    std::ranges::for_each(std::views::zip(inputs, result), [](const auto& entry) static {
        const auto [input, actual] = entry;
        CAPTURE(input.noise.wavelength.z, input.noise.evolution, input.noise.voronoi.feature, input.noise.voronoi.exponent);
        CHECK_THAT(double(actual), WithinAbs(unjittered_voronoi(input), 1e-4));
    });
}

}
