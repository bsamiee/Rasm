#include <algorithm>
#include <array>
#include <ranges>
#include <vector>

#include <catch2/catch_test_macros.hpp>

#include "graphics/shading/dispatch.hxx"

namespace {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(graphics::shading::Probes, "Coverage division distinguishes hidden color from the smallest normal half alpha", "[gpu][shading][alpha]") {
    constexpr std::array alpha{0.0F, 0x1p-14F, 0.125F, 0.75F};
    const auto inputs = alpha | std::views::transform([](float coverage) static {
        const auto factor = coverage > 0 ? coverage : 1.0F;
        return std::array{factor, factor * 2, -factor, coverage};
    }) | std::ranges::to<std::vector>();
    const auto result = probe<std::array<std::array<float, 4>, 3>>("association_probe", inputs);
    std::ranges::for_each(std::views::zip(alpha, inputs, result), [](const auto& observation) static {
        const auto& [coverage, input, colors] = observation;
        const auto& [unpremultiplied, premultiplied, associated] = colors;
        CAPTURE(coverage);
        const std::array straight{1.0F, 2.0F, -1.0F, coverage};
        CHECK(unpremultiplied == straight);
        CHECK(premultiplied == (coverage > 0 ? input : std::array<float, 4>{}));
        CHECK(associated == input);
    });
}

}
