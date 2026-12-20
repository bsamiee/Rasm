#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <vector>

#include "catch2/tolerance.hpp"
#include "dispatch.hpp"

extern "C" {
#include "graphics/shading/primitives.h"
}

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array association_cases{shading_association_case_unpremultiplied, shading_association_case_repremultiplied, shading_association_case_translucent};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(shading::Probes, "Coverage division distinguishes hidden color from the smallest normal half alpha", "[gpu][shading][alpha]") {
    constexpr std::array alpha{0.0F, 0x1p-14F, 0.125F, 0.75F};
    const auto inputs = alpha | std::views::transform([](float coverage) static {
        const auto factor = coverage > 0 ? coverage : 1.0F;
        return std::array{factor, factor * 2, -factor, coverage};
    }) | std::ranges::to<std::vector>();
    const auto result = probe<std::array<float, 4>, association_cases>("association_probe", inputs.size(), inputs);
    std::ranges::for_each(result.zip(alpha, inputs), [](const auto& observation) static {
        const auto& [coverage, input, unpremultiplied, repremultiplied, translucent] = observation;
        CAPTURE(coverage);
        const std::array straight{1.0F, 2.0F, -1.0F, coverage};
        CHECK(unpremultiplied == (coverage > 0 ? straight : std::array<float, 4>{}));
        CHECK(repremultiplied == (coverage > 0 ? input : std::array<float, 4>{}));
        CHECK(translucent == straight);
    });
}

TEST_CASE_METHOD(shading::Probes, "Half precision blends weight the overlap independently of the two exposed regions", "[gpu][shading][blend]") {
    const auto [mode, overlap] = GENERATE(table<Blending_mode_code, double (*)(double, double)>(
        {{blending_mode_code_normal, [](double, double source) { return source; }},
            {blending_mode_code_screen, [](double backdrop, double source) { return 1 - (1 - backdrop) * (1 - source); }},
            {blending_mode_code_multiply, [](double backdrop, double source) { return backdrop * source; }}}));
    constexpr std::array coverages{0.0F, 0.25F, 0.5F, 0.75F, 1.0F};
    constexpr std::array back{0.25F, 0.5F, 0.75F};
    constexpr std::array front{0.75F, 0.25F, 0.5F};
    const auto rows = std::views::indices(coverages.size() * coverages.size())
                      | std::views::transform([&coverages](std::size_t index) { return std::array{coverages[index / coverages.size()], coverages[index % coverages.size()]}; });
    const auto pixels = rows | std::views::transform([&](const auto& row) {
        const auto [back_alpha, front_alpha] = row;
        const auto associated = [](std::array<float, 3> color, float alpha) static {
            const auto [red, green, blue] = color;
            return std::array{alpha * red, alpha * green, alpha * blue, alpha};
        };
        return std::array{associated(back, back_alpha), associated(front, front_alpha)};
    }) | std::ranges::to<std::vector>();
    const auto result = probe<std::array<float, 4>>("blend_alpha_probe", rows.size(), pixels, std::array{std::uint32_t(mode)});
    std::ranges::for_each(std::views::zip(rows, result), [&](const auto& entry) {
        const auto [row, actual] = entry;
        const auto back_alpha = double(row[0]);
        const auto front_alpha = double(row[1]);
        CAPTURE(mode, back_alpha, front_alpha);
        const auto exposed = [&](std::size_t channel) {
            const auto x = double(back[channel]);
            const auto y = double(front[channel]);
            return x * back_alpha * (1 - front_alpha) + y * front_alpha * (1 - back_alpha) + overlap(x, y) * back_alpha * front_alpha;
        };
        CHECK_THAT(actual, Catch::Matchers::RangeEquals(std::array{exposed(0), exposed(1), exposed(2), 1.0 - (1.0 - back_alpha) * (1.0 - front_alpha)}, test::Tolerance{0}));
    });
}

}
