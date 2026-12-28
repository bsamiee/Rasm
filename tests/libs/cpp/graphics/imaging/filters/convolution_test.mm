#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/filters/convolution.h"
}

namespace imaging {

namespace {

using test::metal::Operation_stage;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr imaging_convolution whole{.across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp, .share = 1.0F, .lanes = convolution_lanes_all};
constexpr imaging_deconvolution undoing{
    .filter = {.noise = 0.001F, .smoothness = 10.0F},
    .overshoot = 0.5F,
    .clipping = std::numeric_limits<float>::infinity(),
    .rounds = 1U,
    .across = metal_wrap_mode_code_clamp,
    .down = metal_wrap_mode_code_clamp
};

auto gray(float light) -> std::array<float, 4> { return {light, light, light, 1.0F}; }

auto checks(std::uint32_t x, std::uint32_t y) -> std::array<float, 4> { return gray((x / 8U + y / 16U) % 2U == 0U ? 0.05F : 0.6F); }

auto lens(std::uint32_t x, std::uint32_t y) -> std::array<float, 4> { return gray(std::hypot(x - 4.0, y - 4.0) <= 4.3 ? 1.0F : 0.0F); }

auto spread_over(const Operation_stage& stage, imaging_convolution convolution, id<MTLTexture> scene, id<MTLTexture> spread) -> std::vector<std::array<float, 4>> {
    convolution.width = static_cast<std::uint32_t>(spread.width);
    convolution.height = static_cast<std::uint32_t>(spread.height);
    return stage.picture(imaging_convolution_plan, convolution, imaging_convolution_role_picture, {{imaging_convolution_role_scene, scene}, {imaging_convolution_role_spread, spread}});
}

auto restored(const Operation_stage& stage, imaging_deconvolution settings, std::span<const std::array<float, 4>> recorded, id<MTLTexture> spread) -> std::vector<std::array<float, 4>> {
    settings.filter.width = static_cast<std::uint32_t>(spread.width);
    settings.filter.height = static_cast<std::uint32_t>(spread.height);
    const auto picture = stage.plane([&](std::uint32_t x, std::uint32_t y) { return recorded[y * stage.size.width + x]; });
    return stage.picture(imaging_deconvolution_plan, settings, imaging_deconvolution_role_restored, {{imaging_deconvolution_role_picture, picture}, {imaging_deconvolution_role_spread, spread}});
}

auto missed(
    const Operation_stage& stage, std::span<const std::array<float, 4>> seen, std::regular_invocable<std::uint32_t, std::uint32_t> auto truth, std::predicate<std::uint32_t, std::uint32_t> auto counts)
    -> double {
    return std::sqrt(std::ranges::fold_left(std::views::indices(stage.size.width * stage.size.height), 0.0, [&](double sum, std::uint32_t at) {
        const auto x = at % stage.size.width;
        const auto y = at / stage.size.width;
        const double apart = std::invoke(counts, x, y) ? double{seen[at][1]} - double{std::invoke(truth, x, y)[1]} : 0.0;
        return sum + apart * apart;
    }));
}

auto answered(const Operation_stage& stage, std::span<const imaging_correlation_filter> filters, std::span<const float> weights, imaging_correlation_joining joining, id<MTLTexture> picture)
    -> std::vector<std::array<float, 4>> {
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
    return stage.picture(imaging_correlation_plan, correlation, imaging_correlation_role_answer, {{imaging_correlation_role_picture, picture}});
}

}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [SPREADING]

TEST_CASE("Light lands where the taps of a spread lie, at any size of the spread and the picture and across every border", "[gpu][filters]") {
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
            {9, 3700, 7, 900, metal_wrap_mode_code_black, metal_wrap_mode_code_clamp}}));
    CAPTURE(width, height, across, down, beside, beyond);
    const std::array taps{
        Tap{.across = 0, .down = 0, .weight = {1.0F, 0.0F, 0.25F}},
        Tap{.across = across - 1, .down = 0, .weight = {0.5F, 1.0F, 0.0F}},
        Tap{.across = across / 2, .down = down / 2, .weight = {2.0F, 0.5F, 1.0F}},
        Tap{.across = across / 3, .down = down - 1, .weight = {0.25F, 2.0F, 3.0F}}
    };
    const auto light = [](std::ptrdiff_t x, std::ptrdiff_t y) static {
        const auto lane = [&](std::ptrdiff_t index) { return static_cast<float>((37 * x + 101 * y + 53 * index * (x + 2)) % 211) / 211.0F - 0.25F; };
        return std::array{lane(0), lane(1), lane(2), lane(3)};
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
        const Operation_stage stage{static_cast<std::uint32_t>(width), static_cast<std::uint32_t>(height)};
        const auto spread = stage.plane({static_cast<std::uint32_t>(across), static_cast<std::uint32_t>(down)}, [&](std::uint32_t x, std::uint32_t y) {
            return std::ranges::fold_left(taps, gray(0.0F), [&](const std::array<float, 4>& held, const Tap& tap) {
                const auto here = std::cmp_equal(tap.across, x) && std::cmp_equal(tap.down, y) ? 1.0F : 0.0F;
                return std::array{held[0] + here * tap.weight[0], held[1] + here * tap.weight[1], held[2] + here * tap.weight[2], held[3]};
            });
        });
        const auto actual =
            spread_over(stage, {.across = beside, .down = beyond, .share = 1.0F, .lanes = convolution_lanes_all}, stage.plane([&](std::uint32_t x, std::uint32_t y) { return light(x, y); }), spread);
        std::ranges::for_each(std::views::indices(width * height), [&](std::ptrdiff_t at) {
            const auto x = at % width;
            const auto y = at / width;
            CAPTURE(x, y);
            const auto landed = [&](std::size_t lane) {
                const auto weight = [lane](const Tap& tap) { return lane < 3U ? tap.weight[lane] : (tap.weight[0] + tap.weight[1] + tap.weight[2]) / 3.0F; };
                const auto total = std::ranges::fold_left(taps | std::views::transform(weight), 0.0F, std::plus{});
                return std::ranges::fold_left(taps, 0.0F, [&](float sum, const Tap& tap) {
                    const auto column = placed(beside, x + across / 2 - tap.across, width);
                    const auto row = placed(beyond, y + down / 2 - tap.down, height);
                    return column && row ? sum + weight(tap) / total * light(*column, *row)[lane] : sum;
                });
            };
            CHECK_THAT(actual[static_cast<std::size_t>(at)], Catch::Matchers::RangeEquals(std::array{landed(0U), landed(1U), landed(2U), landed(3U)}, test::Tolerance{2e-5}));
        });
    }
}

TEST_CASE("Light alone spreads above its threshold by its share, keeps coverage, and does so tap by tap as in tiles", "[gpu][filters]") {
    const auto across = GENERATE(5U, 201U);
    CAPTURE(across);
    constexpr std::array dim{0.25F, 0.25F, 0.25F, 0.5F};
    constexpr std::array clear{0.0F, 0.0F, 0.0F, 0.0F};
    @autoreleasepool {
        const Operation_stage stage{9U, 1U};
        const auto beside = stage.plane({across, 1U}, [across](std::uint32_t x, std::uint32_t) { return gray(x == across / 2U - 1U || x == across / 2U + 1U ? 1.0F : 0.0F); });
        const auto scene = stage.plane([&](std::uint32_t x, std::uint32_t) { return x == 4U ? std::array{4.0F, 2.0F, 0.0F, 1.0F} : x == 5U ? clear : dim; });
        const auto actual =
            spread_over(stage, {.across = metal_wrap_mode_code_black, .down = metal_wrap_mode_code_black, .threshold = 1.0F, .share = 0.5F, .lanes = convolution_lanes_light}, scene, beside);
        const std::array expected{dim, dim, dim, std::array{1.0F, 0.625F, 0.25F, 0.5F}, std::array{2.5F, 1.25F, 0.0F, 1.0F}, clear, dim, dim, dim};
        std::ranges::for_each(std::views::indices(expected.size()), [&](std::size_t x) {
            CAPTURE(x);
            CHECK_THAT(actual[x], Catch::Matchers::RangeEquals(expected[x], test::Tolerance{1e-5}));
        });
    }
}

// --- [RESTORING]

TEST_CASE("Detail a shake spread comes back to where it was", "[gpu][filters]") {
    @autoreleasepool {
        const Operation_stage stage{128U, 96U};
        const auto shake = stage.plane({13U, 9U}, [](std::uint32_t x, std::uint32_t y) static { return gray((y == 0U ? 1.0F : 0.0F) + (x == 12U ? 0.5F : 0.0F)); });
        const auto recorded = spread_over(stage, whole, stage.plane(checks), shake);
        const auto inside = [](std::uint32_t x, std::uint32_t y) static { return x >= 16U && x < 112U && y >= 16U && y < 80U; };
        CHECK(missed(stage, restored(stage, undoing, recorded, shake), checks, inside) < 0.4 * missed(stage, recorded, checks, inside));
    }
}

TEST_CASE("Without overshoot a restored pixel stays within the light its spread covers", "[gpu][filters]") {
    constexpr std::int32_t width = 128;
    constexpr std::int32_t height = 96;
    @autoreleasepool {
        const Operation_stage stage{width, height};
        const auto spread = stage.plane({9U, 9U}, lens);
        const auto recorded = spread_over(stage, whole, stage.plane(checks), spread);
        auto bounded = undoing;
        bounded.overshoot = 0.0F;
        const auto actual = restored(stage, bounded, recorded, spread);
        std::ranges::for_each(std::views::indices(width * height), [&](std::int32_t at) {
            const auto x = at % width;
            const auto y = at / width;
            CAPTURE(x, y);
            const auto covered = std::views::indices(81) | std::views::transform([&](std::int32_t tap) {
                return recorded[static_cast<std::size_t>(std::clamp(y + tap / 9 - 4, 0, height - 1) * width + std::clamp(x + tap % 9 - 4, 0, width - 1))][1];
            });
            const auto [least, greatest] = std::ranges::minmax(covered);
            const auto light = actual[static_cast<std::size_t>(at)][1];
            CHECK((light >= least - 1e-6F && light <= greatest + 1e-6F));
        });
    }
}

TEST_CASE("Rounds that estimate clipped light clear the surroundings of a lamp", "[gpu][filters]") {
    @autoreleasepool {
        const Operation_stage stage{128U, 96U};
        const auto spread = stage.plane({9U, 9U}, lens);
        const auto away = [](std::uint32_t x, std::uint32_t y) static { return std::hypot(x - 64.0, y - 48.0); };
        const auto lamp = [&](std::uint32_t x, std::uint32_t y) { return gray(away(x, y) <= 4.0 ? 6.0F : 0.1F); };
        const auto around = [&](std::uint32_t x, std::uint32_t y) { return away(x, y) > 6.0; };
        const auto recorded = spread_over(stage, whole, stage.plane(lamp), spread)
                              | std::views::transform([](const std::array<float, 4>& texel) static { return gray(std::min(texel[1], 1.0F)); })
                              | std::ranges::to<std::vector>();
        const auto left_after = [&](std::uint32_t rounds) {
            const imaging_deconvolution settings{
                .filter = {.noise = 0.003F}, .overshoot = 0.1F, .clipping = 1.0F, .rounds = rounds, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp
            };
            return missed(stage, restored(stage, settings, recorded, spread), lamp, around);
        };
        const auto estimated = left_after(6U);
        CHECK(estimated < 0.7 * left_after(1U));
        CHECK(estimated < 0.9 * missed(stage, recorded, lamp, around));
    }
}

// --- [WEIGHING]

TEST_CASE("A filter weighs each clamped neighbor by the tap at its offset, up to the most taps it may hold", "[gpu][filters]") {
    constexpr std::int32_t width = 5;
    constexpr std::int32_t height = 3;
    constexpr std::uint32_t most = convolution_tap_limit;
    const auto [filter, twist] = GENERATE(table<imaging_correlation_filter, std::uint32_t>(
        {{{.width = 3U, .height = 2U, .left = -1, .top = 0}, 0U},
            {{.width = 3U, .height = 2U, .left = -1, .top = 0}, 5U},
            {{.width = most, .height = 1U, .left = -3, .top = 1}, 5U},
            {{.width = 1U, .height = most, .left = 1, .top = -16'380}, 5U}}));
    CAPTURE(filter.width, filter.height, twist);
    const auto taps = filter.width * filter.height;
    const auto weight = [&](std::uint32_t tap) {
        const auto row = tap / filter.width;
        return static_cast<float>(((tap % filter.width % 7U - 2.0) * (row + 1.0) + twist * (tap % 4U)) / taps);
    };
    const auto weights = std::views::indices(taps) | std::views::transform(weight) | std::ranges::to<std::vector>();
    const auto level = [](std::int32_t x, std::int32_t y) static { return x + (2 * width * y); };
    @autoreleasepool {
        const Operation_stage stage{std::uint32_t{width}, std::uint32_t{height}};
        const auto picture = stage.plane([&](std::uint32_t x, std::uint32_t y) {
            const auto value = static_cast<float>(level(static_cast<std::int32_t>(x), static_cast<std::int32_t>(y)));
            return std::array{value, 2 * value, -value, 1.0F};
        });
        const auto actual = answered(stage, std::span{&filter, 1UZ}, weights, imaging_correlation_joining_sum, picture);
        std::ranges::for_each(std::views::indices(std::int32_t{width * height}), [&](std::int32_t at) {
            const auto x = at % width;
            const auto y = at / width;
            CAPTURE(x, y);
            const auto summed = [&](auto seen) {
                return 2.0 * std::ranges::fold_left(std::views::indices(static_cast<std::int32_t>(taps)), 0.0, [&](double sum, std::int32_t tap) {
                    const auto column = std::clamp(x + filter.left + tap % static_cast<std::int32_t>(filter.width), 0, width - 1);
                    const auto row = std::clamp(y + filter.top + tap / static_cast<std::int32_t>(filter.width), 0, height - 1);
                    return sum + double{weights[static_cast<std::size_t>(tap)]} * seen(column, row);
                });
            };
            const auto light = summed(level);
            const auto coverage = summed([](std::int32_t, std::int32_t) static { return 1; });
            CHECK_THAT(actual[static_cast<std::size_t>(at)], Catch::Matchers::RangeEquals(std::array{light, 2 * light, -light, coverage}, test::Tolerance{.absolute = 1e-4, .relative = 1e-5}));
        });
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
        const Operation_stage stage{std::uint32_t{side}, std::uint32_t{side}};
        const auto dot = stage.plane([](std::uint32_t x, std::uint32_t y) static { return gray(std::cmp_equal(x, middle) && std::cmp_equal(y, middle) ? 1.0F : 0.0F); });
        const auto actual = answered(stage, filters, weights, joining, dot);
        std::ranges::for_each(std::views::indices(side * side), [&](std::int32_t at) {
            const auto x = std::abs(at % side - middle);
            const auto y = std::abs(at / side - middle);
            CAPTURE(x, y);
            CHECK_THAT(actual[static_cast<std::size_t>(at)], Catch::Matchers::RangeEquals(gray(y > 1 || x > 1 ? 0.0F : x == 0 ? both : 6.0F), test::Tolerance{1e-5}));
        });
    }
}

}
