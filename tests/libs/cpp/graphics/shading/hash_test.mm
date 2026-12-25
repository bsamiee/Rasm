#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_adapters.hpp>
#include <catch2/generators/catch_generators_random.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <numbers>
#include <ranges>
#include <utility>
#include <vector>

#include "catch2/tolerance.hpp"
#include "dispatch.hpp"

namespace {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(shading::Probes, "Every hash draws lanes that fill the square in pairs and tell nothing of the next cell", "[gpu][shading][hash]") {
    constexpr std::uint32_t side = 64;
    constexpr auto cells = std::size_t{side} * side;
    constexpr auto lanes = 4UZ;
    constexpr auto bins = 8UZ;
    const auto seed = GENERATE(0U, take(4, random(0U, UINT32_MAX)));
    const auto samples = probe<std::array<float, lanes>, magic_enum::enum_values<shading_hash_case>()>("hash_probe", cells, std::array{side}, std::array{seed});
    const auto examined = [&]<shading_hash_case Hash> {
        const auto draws = samples.template values<Hash>();
        std::ranges::for_each(std::views::indices(lanes * lanes), [&](std::size_t pair) {
            const auto first = pair / lanes;
            const auto second = pair % lanes;
            CAPTURE(Hash, seed, first, second);
            const auto product = [&](std::size_t from, std::size_t to) { return (double(draws[from][first]) - 0.5) * (double(draws[to][second]) - 0.5); };
            const auto related = [&](std::size_t step) {
                return std::ranges::fold_left(std::views::indices(cells) | std::views::transform([&](std::size_t cell) { return product(cell, (cell + step) % cells); }), 0.0, std::plus{}) * 12
                       / double(cells);
            };
            const double six_deviations = 6 / std::sqrt(double(cells));
            CHECK_THAT(related(1), WithinAbs(0, six_deviations));
            CHECK_THAT(related(side), WithinAbs(0, six_deviations));
            std::array<double, bins * bins> counts{};
            std::ranges::for_each(draws, [&](const auto& draw) { counts[static_cast<std::size_t>(draw[first] * float{bins}) * bins + static_cast<std::size_t>(draw[second] * float{bins})] += 1; });
            constexpr double expected = double(cells) / double(counts.size());
            const double spread = std::ranges::fold_left(counts | std::views::transform([](double count) static { return (count - expected) * (count - expected) / expected; }), 0.0, std::plus{});
            CHECK((first == second || spread < double(counts.size()) + 6 * std::sqrt(2 * double(counts.size()))));
        });
    };
    [&]<std::size_t... At>(std::index_sequence<At...>) { (examined.template operator()<magic_enum::enum_value<shading_hash_case>(At)>(), ...); }(
        std::make_index_sequence<magic_enum::enum_count<shading_hash_case>()>{});
}

TEST_CASE_METHOD(shading::Probes, "Stepping a seed moves no pattern by a cell, and no cell draws one word four times", "[gpu][shading][hash]") {
    constexpr std::uint32_t side = 64;
    constexpr auto hashes = magic_enum::enum_values<shading_hash_case>();
    using Draws = std::array<float, 4>;
    const auto seed = GENERATE(0U, take(4, random(0U, UINT32_MAX - 1U)));
    const auto drawn = [&](std::uint32_t field) { return probe<Draws, hashes>("hash_probe", std::size_t{side} * side, std::array{side}, std::array{field}); };
    const auto held = drawn(seed);
    const auto stepped = drawn(seed + 1U);
    const auto examined = [&]<shading_hash_case Hash> {
        const auto before = held.template values<Hash>();
        const auto after = stepped.template values<Hash>();
        CAPTURE(Hash, seed);
        std::ranges::for_each(std::array{1UZ, std::size_t{side}}, [&](std::size_t step) {
            CAPTURE(step);
            CHECK(std::ranges::none_of(std::views::zip(after, before | std::views::drop(step)), [](const auto& pair) static { return std::get<0>(pair) == std::get<1>(pair); }));
            CHECK(std::ranges::none_of(std::views::zip(before, after | std::views::drop(step)), [](const auto& pair) static { return std::get<0>(pair) == std::get<1>(pair); }));
        });
        CHECK(std::ranges::none_of(before, [](const Draws& draws) static { return std::ranges::max(draws) <= std::ranges::min(draws); }));
    };
    [&]<std::size_t... At>(std::index_sequence<At...>) { (examined.template operator()<hashes[At]>(), ...); }(std::make_index_sequence<hashes.size()>{});
}

TEST_CASE_METHOD(shading::Probes, "Uniform draws keep the share of their word and never reach either end", "[gpu][shading][hash]") {
    constexpr auto count = 1U << 14U;
    const auto words =
        std::views::indices(count) | std::views::transform([](unsigned sample) static { return std::uint32_t((std::uint64_t{sample} * UINT32_MAX) / (count - 1U)); }) | std::ranges::to<std::vector>();
    const auto draws = probe<float>("unit_draws_probe", words.size(), words);
    CHECK_THAT(draws, Catch::Matchers::RangeEquals(words | std::views::transform([](unsigned word) static { return double(word) * 0x1p-32; }), test::Tolerance{0x1p-23}));
    CHECK(std::ranges::all_of(draws, [](float draw) static { return draw > 0 && draw < 1; }));
}

TEST_CASE_METHOD(shading::Probes, "Normal and error quantiles return to their probability down to tails below the ulp of one", "[gpu][shading][hash]") {
    const std::array probabilities{0x1p-28F, 0x1p-26F, 1e-6F, 1e-4F, 0.01F, 0.1F, 0.4375F, 0.5F, 0.9F, 0.99F, 0.9999F, 1.0F - 1e-6F};
    const auto result = probe<std::array<float, 3>>("quantile_probe", probabilities.size(), probabilities);
    std::ranges::for_each(std::views::zip(probabilities, result), [](const auto& entry) static {
        const auto& [probability, quantiles] = entry;
        CAPTURE(probability);
        const auto chance = double(probability);
        const double side = chance <= 0.5 ? -1 : 1;
        const auto tail = [side](float quantile) { return 0.5 * std::erfc(side * double(quantile) / std::numbers::sqrt2); };
        CHECK_THAT(tail(quantiles[0]), WithinRel(std::min(chance, 1 - chance), 1e-3));
        CHECK_THAT(tail(quantiles[1]), WithinRel(std::min(chance, 1 - chance), 1e-3));
        CHECK_THAT(std::erf(double(quantiles[2])), WithinAbs(2 * chance - 1, 2e-6));
    });
}

}
