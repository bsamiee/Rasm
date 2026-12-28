#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <initializer_list>
#include <optional>
#include <ranges>
#include <string_view>
#include <vector>

#include "graphics/emulation/image.hpp"
#include "graphics/emulation/kernel.hpp"

namespace graphics::emulation {

namespace {

// --- [FIXTURES] ------------------------------------------------------------------------

struct alignas(16) Row {
    std::array<float, 4U> lanes{};
};

auto bound(std::initializer_list<void*> buffers, std::array<std::uint32_t, 3U> grid) -> Bindings {
    Bindings bindings{.grid = grid};
    std::ranges::copy(buffers, bindings.buffers.begin());
    return bindings;
}

auto ran(std::string_view name, const Bindings& bindings) -> bool {
    const auto* const kernel = kernel_named(name);
    CAPTURE(name);
    REQUIRE(kernel != nullptr);
    return dispatch(*kernel, bindings);
}

struct Lanes_read {
    static constexpr auto untouched = 99U;

    std::vector<std::uint32_t> ranks = std::vector<std::uint32_t>(40U);
    std::vector<std::uint32_t> next = std::vector<std::uint32_t>(40U);
    std::vector<std::uint32_t> reached = std::vector<std::uint32_t>(40U, untouched);

    Lanes_read() {
        auto bindings = bound({ranks.data(), next.data(), reached.data()}, {40U, 1U, 1U});
        bindings.group = bindings.grid;
        CHECK(ran("lanes_read", bindings));
    }

    static auto each(auto stated) -> std::vector<std::uint32_t> {
        return std::views::indices(40U) | std::views::transform([&](std::uint32_t at) { return stated(at % 32U, at < 32U); }) | std::ranges::to<std::vector>();
    }
};

}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [GROUPS]

TEST_CASE("a group reads after a barrier what each of its SIMD groups left, and a partial last group too", "[groups]") {
    auto values = std::views::indices(200U) | std::ranges::to<std::vector>();
    std::vector<std::uint32_t> totals(4U);
    CHECK(ran("group_totals", bound({values.data(), totals.data()}, {200U, 1U, 1U})));
    CHECK(totals == std::vector{2'016U, 6'112U, 10'208U, 1'564U});
}

TEST_CASE("a dispatch is refused when a thread ends while its group waits at a barrier", "[groups]") {
    const auto [meeting, whole] = GENERATE(table<std::uint32_t, bool>({{4U, true}, {3U, false}}));
    CAPTURE(meeting);
    auto held = meeting;
    CHECK(ran("barrier_reached", bound({&held}, {4U, 1U, 1U})) == whole);
}

// --- [LANES]

TEST_CASE("an exclusive prefix sum counts the lanes before each, from the start of every SIMD group", "[lanes]") {
    CHECK(Lanes_read{}.ranks == Lanes_read::each([](std::uint32_t lane, bool) static { return (lane + 2U) / 3U; }));
}

TEST_CASE("a shuffle down reads the next lane, and the last lane keeps its own", "[lanes]") {
    const auto stated = Lanes_read::each([](std::uint32_t lane, bool) static { return 10U * std::min(lane + 1U, 31U); });
    CHECK_THAT(Lanes_read{}.next | std::views::take(32), Catch::Matchers::RangeEquals(stated | std::views::take(32)));
}

TEST_CASE("a sum inside a branch counts the lanes that took it, and leaves the others alone", "[lanes]") {
    CHECK(Lanes_read{}.reached == Lanes_read::each([](std::uint32_t lane, bool full) static { return lane % 2U != 0U ? Lanes_read::untouched : full ? 16U : 4U; }));
}

// --- [ATOMICS]

TEST_CASE("atomics lose nothing when every worker adds to one place", "[atomics]") {
    std::vector<std::uint32_t> bins(4U);
    std::vector<float> sum(1U);
    CHECK(ran("tallied", bound({bins.data(), sum.data()}, {512U, 512U, 1U})));
    CHECK(bins == std::vector(4U, 65'536U));
    CHECK(sum == std::vector{131'072.0F});
}

// --- [TENSORS]

TEST_CASE("a SIMD group shares the product of two matrices, and changes its part before storing it", "[tensors]") {
    const auto filled = [](std::uint32_t rows, std::uint32_t columns, auto stated) static {
        return std::views::indices(rows * columns) | std::views::transform([&](std::uint32_t at) { return static_cast<float>(stated(at / columns, at % columns)); }) | std::ranges::to<std::vector>();
    };
    auto left = filled(32U, 8U, [](std::uint32_t row, std::uint32_t column) static { return 10U * row + column; });
    auto right = filled(8U, 4U, [](std::uint32_t row, std::uint32_t column) static { return row == column + 1U ? 2U : 0U; });
    std::vector<float> product(32UZ * 4UZ);
    CHECK(ran("multiplied", bound({left.data(), right.data(), product.data()}, {32U, 1U, 1U})));
    CHECK(product == filled(32U, 4U, [](std::uint32_t row, std::uint32_t column) static { return 2U * (10U * row + column + 1U) + 1U; }));
}

// --- [TEXTURES]

TEST_CASE("a linear sample a quarter past a pixel weighs its neighbors, across the edge of a repeated picture", "[textures]") {
    std::vector<std::uint8_t> pixels{0U, 255U, 153U, 102U};
    std::vector<float> drawn(4U);
    const Image_level stored{.first = pixels.data(), .row = 2U, .slice = 4U, .width = 2U, .height = 2U};
    const Image_level written{.first = drawn.data(), .row = 2U * sizeof(float), .slice = 4U * sizeof(float), .width = 2U, .height = 2U};
    const Image picture{.level = &stored, .lanes = 1U, .scalar = Image_scalar::unorm8};
    const Image out{.level = &written, .lanes = 1U};
    auto bindings = bound({}, {2U, 2U, 1U});
    bindings.textures[0] = &out;
    bindings.textures[1] = &picture;
    CHECK(ran("filtered", bindings));
    CHECK_THAT(drawn, Catch::Matchers::RangeEquals(std::array{0.325F, 0.675F, 0.475F, 0.525F}, [](float got, float want) static { return std::abs(got - want) < 1.0e-6F; }));
}

// --- [SHADERS]

TEST_CASE("a constant that follows a function constant is worked out again for every dispatch", "[shaders]") {
    const auto [stated, want] = GENERATE(table<std::optional<std::uint32_t>, std::uint32_t>({{7U, 70U}, {2U, 20U}, {std::nullopt, 1U}}));
    CAPTURE(want);
    std::vector<std::uint32_t> values(3U);
    auto bindings = bound({values.data()}, {3U, 1U, 1U});
    std::ranges::for_each(stated, [&](std::uint32_t value) { bindings.state(0U, value); });
    CHECK(ran("constant_followed", bindings));
    CHECK(values == std::vector(3U, want));
}

TEST_CASE("a shader in the form most are published in colors its records from its constants and buffers", "[shaders]") {
    std::vector<Row> colors(4U);
    std::vector<float> weights{1.0F, 2.0F, 3.0F};
    Row image{.lanes = {640.0F, 360.0F, 2.0F}};
    CHECK(ran("colored", bound({colors.data(), weights.data(), &image}, {2U, 1U, 1U})));
    CHECK_THAT(colors[0].lanes | std::views::take(3), Catch::Matchers::RangeEquals(std::array{0.5F, 1.0F, 2.0F}));
    CHECK_THAT(colors[1].lanes[0], Catch::Matchers::WithinULP(9.5F, 0));
    CHECK_THAT(colors[2].lanes | std::views::take(3), Catch::Matchers::RangeEquals(std::array{0.75F, 1.5F, 3.0F}));
    CHECK_THAT(colors[3].lanes[0], Catch::Matchers::WithinULP(10.75F, 0));
}

TEST_CASE("each kernel instantiated on one line answers to its own name", "[shaders]") {
    const auto [name, want] = GENERATE(table<std::string_view, std::vector<float>>({{"scaled_by_3", {3.0F, 6.0F}}, {"scaled_by_5", {5.0F, 10.0F}}}));
    std::vector<float> values{1.0F, 2.0F};
    CHECK(ran(name, bound({values.data()}, {2U, 1U, 1U})));
    CHECK(values == want);
}

}
