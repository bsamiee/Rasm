#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <optional>
#include <ranges>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/scheduling/plan.hpp"
#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/filters/convolution.h"
}

namespace imaging {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto with_plan(const imaging_convolution& convolution, const scheduling_request& request, std::invocable<const scheduling_plan&> auto read) {
    std::vector<std::max_align_t> storage(imaging_convolution_plan(&convolution, &request, nullptr, 0U, nullptr) / sizeof(std::max_align_t) + 1U);
    REQUIRE(imaging_convolution_plan(&convolution, &request, storage.data(), storage.size() * sizeof(std::max_align_t), nullptr) > 0U);
    return std::invoke(read, *static_cast<const scheduling_plan*>(__builtin_assume_aligned(storage.data(), alignof(scheduling_plan))));
}

auto named(const scheduling_plan& plan, std::string_view function) -> std::vector<scheduling_pass> {
    return data::outcomes::borrowed(plan.passes, plan.pass_count) | std::views::filter([function](const scheduling_pass& pass) { return pass.function == function; }) | std::ranges::to<std::vector>();
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Light lands where the taps of a spread lie, at any size of the spread and across every border", "[gpu][optics]") {
    struct Tap {
        std::ptrdiff_t across;
        std::ptrdiff_t down;
        std::array<float, 3> weight;
    };

    const auto [width, height, across, down, beside, beyond] = GENERATE(table<std::ptrdiff_t, std::ptrdiff_t, std::ptrdiff_t, std::ptrdiff_t, metal_wrap_mode_code, metal_wrap_mode_code>(
        {{40, 30, 5, 3, metal_wrap_mode_code_black, metal_wrap_mode_code_clamp},
            {150, 90, 33, 65, metal_wrap_mode_code_mirror, metal_wrap_mode_code_periodic},
            {300, 20, 128, 129, metal_wrap_mode_code_clamp, metal_wrap_mode_code_mirror},
            {90, 70, 200, 40, metal_wrap_mode_code_clamp, metal_wrap_mode_code_black},
            {61, 47, 300, 270, metal_wrap_mode_code_periodic, metal_wrap_mode_code_mirror},
            {35, 700, 7, 900, metal_wrap_mode_code_black, metal_wrap_mode_code_clamp}}));
    CAPTURE(width, height, across, down, beside, beyond);
    const std::array taps{
        Tap{.across = 0, .down = 0, .weight = {1.0F, 0.0F, 0.25F}},
        Tap{.across = across - 1, .down = 0, .weight = {0.5F, 1.0F, 0.0F}},
        Tap{.across = across / 2, .down = down / 2, .weight = {2.0F, 0.5F, 1.0F}},
        Tap{.across = across / 3, .down = down - 1, .weight = {0.25F, 2.0F, 3.0F}}
    };
    const auto scene = [](std::ptrdiff_t x, std::ptrdiff_t y) static {
        const auto value = [&](std::ptrdiff_t lane) { return static_cast<float>((37 * x + 101 * y + 53 * lane * (x + 2)) % 211) / 211.0F - 0.25F; };
        return std::array{value(0), value(1), value(2), value(3)};
    };
    const auto placed = [](metal_wrap_mode_code mode, std::ptrdiff_t at, std::ptrdiff_t size) static -> std::optional<std::ptrdiff_t> {
        const auto lap = ((at % (2 * size)) + 2 * size) % (2 * size);
        switch (mode) {
        case metal_wrap_mode_code_black:
            return at >= 0 && at < size ? std::optional{at} : std::nullopt;
        case metal_wrap_mode_code_clamp:
            return std::clamp(at, std::ptrdiff_t{0}, size - 1);
        case metal_wrap_mode_code_periodic:
            return lap % size;
        case metal_wrap_mode_code_mirror:
            return lap < size ? lap : 2 * size - 1 - lap;
        }
        __builtin_verbose_trap("Test border", "Unknown wrap mode");
    };
    @autoreleasepool {
        const auto [columns, rows] = std::pair{static_cast<std::uint32_t>(width), static_cast<std::uint32_t>(height)};
        const auto [taps_across, taps_down] = std::pair{static_cast<std::uint32_t>(across), static_cast<std::uint32_t>(down)};
        const test::metal::Operation_stage stage{columns, rows};
        const auto spread = stage.plane({taps_across, taps_down}, [&](std::uint32_t x, std::uint32_t y) {
            return std::ranges::fold_left(taps, std::array{0.0F, 0.0F, 0.0F, 1.0F}, [&](std::array<float, 4> held, const Tap& tap) {
                const auto here = std::cmp_equal(tap.across, x) && std::cmp_equal(tap.down, y) ? 1.0F : 0.0F;
                return std::array{held[0] + here * tap.weight[0], held[1] + here * tap.weight[1], held[2] + here * tap.weight[2], held[3]};
            });
        });
        const imaging_convolution convolution{.width = taps_across, .height = taps_down, .across = beside, .down = beyond, .threshold = 0.0F, .share = 1.0F, .lanes = convolution_lanes_all};
        const auto actual = stage.picture(imaging_convolution_plan,
            convolution,
            imaging_convolution_role_picture,
            {{.role = imaging_convolution_role_scene, .object = stage.plane([&](std::uint32_t x, std::uint32_t y) { return scene(x, y); })},
                {.role = imaging_convolution_role_spread, .object = spread}});
        std::ranges::for_each(std::views::indices(actual.size()), [&](std::size_t at) {
            const auto [x, y] = std::pair{static_cast<std::ptrdiff_t>(at) % width, static_cast<std::ptrdiff_t>(at) / width};
            CAPTURE(x, y);
            const auto landed = [&](std::size_t lane) {
                const auto weight = [lane](const Tap& tap) { return lane < 3U ? tap.weight[lane] : (tap.weight[0] + tap.weight[1] + tap.weight[2]) / 3.0F; };
                const auto total = std::ranges::fold_left(taps | std::views::transform(weight), 0.0F, std::plus{});
                return std::ranges::fold_left(taps, 0.0F, [&](float sum, const Tap& tap) {
                    const auto column = placed(beside, x + across / 2 - tap.across, width);
                    const auto row = placed(beyond, y + down / 2 - tap.down, height);
                    return column && row ? sum + weight(tap) / total * scene(*column, *row)[lane] : sum;
                });
            };
            CHECK_THAT(actual[at], Catch::Matchers::RangeEquals(std::array{landed(0), landed(1), landed(2), landed(3)}, test::Tolerance{2e-5}));
        });
    }
}

TEST_CASE("Light alone spreads above its threshold by its share, keeps coverage, and does so tap by tap as in tiles", "[gpu][optics]") {
    const auto across = GENERATE(5U, 201U);
    CAPTURE(across);
    @autoreleasepool {
        const test::metal::Operation_stage stage{9U, 1U};
        const auto spread = stage.plane({across, 1U}, [across](std::uint32_t x, std::uint32_t) {
            const auto side = x == across / 2U - 1U || x == across / 2U + 1U ? 1.0F : 0.0F;
            return std::array{side, side, side, 1.0F};
        });
        const auto scene = stage.plane([](std::uint32_t x, std::uint32_t) static {
            constexpr std::array dim{0.25F, 0.25F, 0.25F, 0.5F};
            return x == 4U ? std::array{4.0F, 2.0F, 0.0F, 1.0F} : x == 5U ? std::array<float, 4>{} : dim;
        });
        const imaging_convolution convolution{
            .width = across, .height = 1U, .across = metal_wrap_mode_code_black, .down = metal_wrap_mode_code_black, .threshold = 1.0F, .share = 0.5F, .lanes = convolution_lanes_light
        };
        const auto actual = stage.picture(imaging_convolution_plan,
            convolution,
            imaging_convolution_role_picture,
            {{.role = imaging_convolution_role_scene, .object = scene}, {.role = imaging_convolution_role_spread, .object = spread}});
        constexpr std::array dim{0.25F, 0.25F, 0.25F, 0.5F};
        constexpr std::array expected{dim, dim, dim, std::array{1.0F, 0.625F, 0.25F, 0.5F}, std::array{2.5F, 1.25F, 0.0F, 1.0F}, std::array<float, 4>{}, dim, dim, dim};
        std::ranges::for_each(std::views::zip(actual, expected), [](const auto& row) static {
            const auto& [texel, wanted] = row;
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(wanted, test::Tolerance{1e-5}));
        });
    }
}

TEST_CASE("Tiles of a spread fill every row of the picture once, whatever the spread reaches", "[optics]") {
    const auto [across, down] = GENERATE(table<std::uint32_t, std::uint32_t>({{65U, 65U}, {129U, 9U}, {257U, 130U}, {900U, 700U}}));
    const auto [width, height] = GENERATE(table<std::uint32_t, std::uint32_t>({{3840U, 2160U}, {120U, 4000U}, {1U, 1U}}));
    CAPTURE(across, down, width, height);
    const imaging_convolution convolution{
        .width = across, .height = down, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_black, .threshold = 0.0F, .share = 1.0F, .lanes = convolution_lanes_all
    };
    const scheduling_request request{.width = width, .height = height, .held = (1ULL << imaging_convolution_role_scene) | (1ULL << imaging_convolution_role_spread)};
    with_plan(convolution, request, [&](const scheduling_plan& plan) {
        const auto joins = named(plan, "imaging_convolution_join");
        CHECK(std::ranges::fold_left(joins, 0U, [&](std::uint32_t row, const scheduling_pass& pass) {
            CHECK(pass.origin[1] == row);
            CHECK(pass.grid[0] == width);
            return row + pass.grid[1];
        }) == height);
        CHECK(named(plan, "imaging_convolution_product").size() == joins.size());
        CHECK(named(plan, "imaging_convolution_spread").empty());
        CHECK(std::ranges::count(data::outcomes::borrowed(plan.resources, plan.resource_count), scheduling_source_prepared, &scheduling_resource::source) == 1);
    });
}

TEST_CASE("A spread of few taps is laid tap by tap, unless its transform is asked for", "[optics]") {
    const imaging_convolution convolution{
        .width = 8U, .height = 8U, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp, .threshold = 1.0F, .share = 0.5F, .lanes = convolution_lanes_light
    };
    constexpr std::uint64_t held = (1ULL << imaging_convolution_role_scene) | (1ULL << imaging_convolution_role_spread);
    CHECK(with_plan(convolution, {.width = 640U, .height = 480U, .held = held}, [](const scheduling_plan& plan) static { return named(plan, "imaging_convolution_taps").size() == plan.pass_count; }));
    with_plan(convolution, {.width = 640U, .height = 480U, .held = held, .wanted = 1ULL << imaging_convolution_role_spectrum}, [](const scheduling_plan& plan) static {
        const auto passes = data::outcomes::borrowed(plan.passes, plan.pass_count)
                            | std::views::transform([](const scheduling_pass& pass) static { return std::string{pass.function}; })
                            | std::ranges::to<std::vector>();
        CHECK_THAT(passes, Catch::Matchers::RangeEquals(std::vector<std::string>{"imaging_convolution_spread", "imaging_fourier_lines", "imaging_convolution_total"}));
    });
}

TEST_CASE("A filter weighs each clamped neighbor by the tap at its offset, in one sweep or in two", "[gpu][filters]") {
    constexpr std::int32_t width = 5;
    constexpr std::int32_t height = 3;
    constexpr imaging_correlation_filter filter{.width = 3U, .height = 2U, .left = -1, .top = 0};
    const auto [weights, sweeps] = GENERATE(table<std::array<float, 6>, std::size_t>({{{0.125F, 0.25F, 0.375F, -0.125F, 0.625F, -0.25F}, 1U}, {{0.125F, 0.25F, 0.375F, -0.25F, -0.5F, -0.75F}, 2U}}));
    CAPTURE(sweeps);
    const imaging_correlation correlation{
        .filters = &filter,
        .filter_count = 1U,
        .weights = weights.data(),
        .weight_count = weights.size(),
        .joining = imaging_correlation_joining_sum,
        .gain = 2.0F,
        .across = metal_wrap_mode_code_clamp,
        .down = metal_wrap_mode_code_clamp
    };
    const auto ramp = [](std::int32_t x, std::int32_t y) static { return static_cast<float>(x + (2 * width * y)); };
    @autoreleasepool {
        const test::metal::Operation_stage stage{std::uint32_t{width}, std::uint32_t{height}};
        const auto picture = stage.plane([&](std::uint32_t x, std::uint32_t y) {
            const float value = ramp(static_cast<std::int32_t>(x), static_cast<std::int32_t>(y));
            return std::array{value, 2 * value, -value, 1.0F};
        });
        const auto actual = stage.picture(imaging_correlation_plan, correlation, imaging_correlation_role_answer, {{.role = imaging_correlation_role_picture, .object = picture}});
        std::ranges::for_each(std::views::indices(std::int32_t{width * height}), [&](std::int32_t at) {
            const auto [x, y] = std::pair{at % width, at / width};
            CAPTURE(x, y);
            const auto weighed = [&](std::int32_t tap) { return weights.at(static_cast<std::size_t>(tap)) * ramp(std::clamp(x + tap % 3 - 1, 0, width - 1), std::clamp(y + tap / 3, 0, height - 1)); };
            const auto sum = 2.0F * std::ranges::fold_left(std::views::indices(6) | std::views::transform(weighed), 0.0F, std::plus{});
            const auto coverage = 2.0F * std::ranges::fold_left(weights, 0.0F, std::plus{});
            CHECK_THAT(actual[static_cast<std::size_t>(at)], Catch::Matchers::RangeEquals(std::array{sum, 2 * sum, -sum, coverage}, test::Tolerance{1e-4}));
        });
    }
    const scheduling_request request{.width = std::uint32_t{width}, .height = std::uint32_t{height}, .kept = 0U, .held = 1ULL << imaging_correlation_role_picture, .wanted = 0U};
    std::vector<std::max_align_t> storage(imaging_correlation_plan(&correlation, &request, nullptr, 0U, nullptr) / sizeof(std::max_align_t) + 1U);
    REQUIRE(imaging_correlation_plan(&correlation, &request, storage.data(), storage.size() * sizeof(std::max_align_t), nullptr) > 0U);
    CHECK(static_cast<const scheduling_plan*>(__builtin_assume_aligned(storage.data(), alignof(scheduling_plan)))->pass_count == sweeps);
}

TEST_CASE("A filter sums every tap up to the most it may hold", "[gpu][filters]") {
    constexpr auto taps = std::uint32_t{convolution_tap_limit};
    constexpr auto square = 1U << ((std::bit_width(taps) - 1U) / 2U);
    const auto [across, down] = GENERATE_COPY(table<std::uint32_t, std::uint32_t>({{taps, 1U}, {1U, taps}, {square, square}}));
    CAPTURE(across, down);
    @autoreleasepool {
        const test::metal::Operation_stage stage{2U, 2U};
        const imaging_correlation_filter filter{.width = across, .height = down, .left = -static_cast<std::int32_t>(across / 2U), .top = -static_cast<std::int32_t>(down / 2U)};
        const std::vector weights(taps, 1.0F / static_cast<float>(taps));
        constexpr std::array white{1.0F, 1.0F, 1.0F, 1.0F};
        const imaging_correlation correlation{
            .filters = &filter,
            .filter_count = 1U,
            .weights = weights.data(),
            .weight_count = weights.size(),
            .joining = imaging_correlation_joining_sum,
            .gain = 1.0F,
            .across = metal_wrap_mode_code_clamp,
            .down = metal_wrap_mode_code_clamp
        };
        const auto actual = stage.picture(imaging_correlation_plan,
            correlation,
            imaging_correlation_role_answer,
            {{.role = imaging_correlation_role_picture, .object = stage.plane([&](std::uint32_t, std::uint32_t) { return white; })}});
        CHECK(std::ranges::all_of(actual, [&](const auto& texel) { return std::ranges::equal(texel, white, [](float found, float wanted) static { return std::abs(found - wanted) <= 1e-5F; }); }));
    }
}

TEST_CASE("Filters of several sizes answer with the strongest of them or the root of the sum of their squares", "[gpu][filters]") {
    const auto [joining, both] = GENERATE(table<imaging_correlation_joining, float>({{imaging_correlation_joining_norm, 10.0F}, {imaging_correlation_joining_strongest, 8.0F}}));
    CAPTURE(joining);
    constexpr std::int32_t side = 7;
    constexpr std::int32_t middle = side / 2;
    constexpr std::array filters{imaging_correlation_filter{.width = 3U, .height = 3U, .left = -1, .top = -1}, imaging_correlation_filter{.width = 1U, .height = 3U, .left = 0, .top = -1}};
    constexpr std::array weights{3.0F, 3.0F, 3.0F, 3.0F, 3.0F, 3.0F, 3.0F, 3.0F, 3.0F, -4.0F, -4.0F, -4.0F};
    @autoreleasepool {
        const test::metal::Operation_stage stage{std::uint32_t{side}, std::uint32_t{side}};
        const auto dot = stage.plane([](std::uint32_t x, std::uint32_t y) static {
            const float light = std::cmp_equal(x, middle) && std::cmp_equal(y, middle) ? 1.0F : 0.0F;
            return std::array{light, light, light, 1.0F};
        });
        const imaging_correlation correlation{
            .filters = filters.data(),
            .filter_count = filters.size(),
            .weights = weights.data(),
            .weight_count = weights.size(),
            .joining = joining,
            .gain = 2.0F,
            .across = metal_wrap_mode_code_clamp,
            .down = metal_wrap_mode_code_clamp
        };
        const auto actual = stage.picture(imaging_correlation_plan, correlation, imaging_correlation_role_answer, {{.role = imaging_correlation_role_picture, .object = dot}});
        std::ranges::for_each(std::views::indices(side * side), [&](std::int32_t at) {
            const auto [x, y] = std::pair{std::abs(at % side - middle), std::abs(at / side - middle)};
            CAPTURE(x, y);
            const float answer = y > 1 || x > 1 ? 0.0F : x == 0 ? both : 6.0F;
            CHECK_THAT(actual[static_cast<std::size_t>(at)], Catch::Matchers::RangeEquals(std::array{answer, answer, answer, 1.0F}, test::Tolerance{1e-5}));
        });
    }
}

}
