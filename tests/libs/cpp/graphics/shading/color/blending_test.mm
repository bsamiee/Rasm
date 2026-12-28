#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <array>
#include <ranges>
#include <vector>

#include "graphics/shading/dispatch.hpp"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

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

}
