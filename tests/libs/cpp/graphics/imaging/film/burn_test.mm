#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <iterator>
#include <memory>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/scheduling/plan.hpp"
#include "metal/operation.hpp"

extern "C" {
#include "graphics/imaging/film/burn.h"
#include "graphics/imaging/film/frame.h"
#include "graphics/imaging/film/presets.h"
}

namespace imaging {

namespace {

using test::metal::Operation_stage;

// --- [TYPES] ---------------------------------------------------------------------------

struct Place {
    double x;
    double y;
};

struct Shot {
    static constexpr std::uint32_t width = 240U;
    static constexpr std::uint32_t height = 166U;

    Operation_stage stage{width, height};
    Imaging_film_burning burning;

    explicit Shot(const Imaging_film_burn& burn, const Film_gauge& gauge = film_gauge_super8)
        : burning{imaging_film_burning_shown(burn, {}, gauge, width, height, 0.0)} {}

    auto place(std::size_t texel) const -> Place {
        const auto across = static_cast<double>(texel % width) + 0.5 - 0.5 * width;
        const auto down = static_cast<double>(texel / width) + 0.5 - 0.5 * height;
        return {.x = across * double{burning.frame.pixel}, .y = down * double{burning.frame.pixel}};
    }

    auto scene(std::regular_invocable<Place> auto light) const -> id<MTLTexture> {
        return stage.plane([&](std::uint32_t x, std::uint32_t y) {
            const auto level = static_cast<float>(std::invoke(light, place(std::size_t{y} * width + x)));
            return std::array{level, level, level, 1.0F};
        });
    }

    auto seen(double seconds, id<MTLTexture> picture) const -> std::vector<std::array<float, 4>> {
        auto asked = burning;
        asked.seconds = seconds;
        return stage.picture(imaging_film_burn_plan, asked, imaging_film_burn_role_transmitted, {{.role = imaging_film_burn_role_picture, .object = picture}});
    }

    auto played(std::span<const double> times, id<MTLTexture> picture) const -> std::vector<std::array<float, 4>> {
        const std::unique_ptr<graphics_stream, std::constant_wrapper<graphics_stream_destroy>> stream{graphics_stream_create()};
        const auto drawn = stage.plane(stage.size);
        std::array<graphics_resource, imaging_film_burn_role_transmitted + 1U> resources{};
        resources[imaging_film_burn_role_picture].object = picture;
        resources[imaging_film_burn_role_transmitted].object = drawn;
        auto asked = burning;
        std::ranges::for_each(times, [&](double seconds) {
            asked.before = asked.seconds;
            asked.seconds = seconds;
            const graphics_operation operation{
                .planner = graphics::scheduling::planner_of<imaging_film_burn_plan>,
                .record = &asked,
                .request = {.width = width, .height = height, .held = 1ULL << imaging_film_burn_role_picture},
                .resources = resources.data(),
                .resource_count = resources.size(),
                .stream = stream.get()
            };
            REQUIRE(graphics_session_run(stage.session.get(), &operation, 1U, nullptr, nullptr) == scheduling_status_done);
        });
        std::vector<std::array<float, 4>> texels(std::size_t{width} * height);
        [drawn getBytes:texels.data() bytesPerRow:width * sizeof(texels.front()) fromRegion:MTLRegionMake2D(0U, 0U, width, height) mipmapLevel:0U];
        return texels;
    }

    auto median(const std::vector<std::array<float, 4>>& texels, std::size_t lane, std::predicate<Place> auto within) const -> double {
        auto held = std::views::indices(texels.size()) | std::views::filter([&](std::size_t at) { return std::invoke(within, place(at)); }) | std::views::transform([&](std::size_t at) {
            return texels[at][lane];
        }) | std::ranges::to<std::vector>();
        REQUIRE(!held.empty());
        const auto middle = std::ranges::next(held.begin(), std::ranges::ssize(held) / 2);
        std::ranges::nth_element(held, middle);
        return double{*middle};
    }
};

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr double black_film = 0.0016;
constexpr double clear_film = 0.6;

auto opened(const std::vector<std::array<float, 4>>& texels) -> std::vector<bool> {
    return texels | std::views::transform([](const std::array<float, 4>& texel) static { return texel[3] < 0.5F; }) | std::ranges::to<std::vector>();
}

auto area(const std::vector<bool>& hole) -> double { return static_cast<double>(std::ranges::count(hole, true)); }

auto pieces(const std::vector<bool>& hole) -> int {
    constexpr auto width = std::size_t{Shot::width} + 1U;
    const auto held = [&](std::size_t x, std::size_t y) { return x > 0U && y > 0U && x <= Shot::width && y <= Shot::height && hole[(y - 1U) * Shot::width + x - 1U] ? 1U : 0U; };
    const auto corners = std::ranges::fold_left(std::views::indices(width * (Shot::height + 1U)), 0, [&](int sum, std::size_t at) {
        const auto x = at % width;
        const auto y = at / width;
        const auto quad = held(x, y) | held(x + 1U, y) << 1U | held(x, y + 1U) << 2U | held(x + 1U, y + 1U) << 3U;
        const auto filled = std::popcount(quad);
        return sum + (filled == 1 ? 1 : filled == 3 ? -1 : quad == 0b0110U || quad == 0b1001U ? 2 : 0);
    });
    return corners / 4;
}

auto inside(Place at, Place low, Place high) -> bool { return at.x > low.x && at.x < high.x && at.y > low.y && at.y < high.y; }

auto apart(Place at, packed_float2 from) -> double { return std::hypot(at.x - double{from.x}, at.y - double{from.y}); }

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Film that has not stopped yet passes its picture as it is", "[gpu][film]") {
    @autoreleasepool {
        Shot shot{imaging_film_burn_stuck_frame};
        shot.burning.stop.start = 2.0F;
        const auto light = [](Place at) static { return at.x < 0.0 ? 0.4 : 0.05; };
        const auto texels = shot.seen(2.0, shot.scene(light));
        const auto furthest = std::ranges::fold_left(std::views::indices(texels.size()), 0.0, [&](double most, std::size_t at) {
            return std::max({most, std::abs(double{texels[at][1]} / light(shot.place(at)) - 1.0), std::abs(1.0 - double{texels[at][3]})});
        });
        CHECK(furthest < 4e-3);
    }
}

TEST_CASE("A bar across a lit window stays red and dark between its panes until the emulsion melts", "[gpu][film]") {
    @autoreleasepool {
        const auto seconds = GENERATE(5.0, 8.0);
        CAPTURE(seconds);
        const Shot shot{imaging_film_burn_stuck_frame};
        const auto bar = [](Place at) static { return inside(at, {.x = 150.0, .y = -500.0}, {.x = 650.0, .y = 1500.0}); };
        const auto panes = [&](Place at) { return inside(at, {.x = -700.0, .y = -500.0}, {.x = 1500.0, .y = 1500.0}) && !bar(at); };
        const auto texels = shot.seen(seconds, shot.scene([&](Place at) { return panes(at) ? clear_film : black_film; }));
        const auto middle_of_bar = [](Place at) static { return inside(at, {.x = 230.0, .y = 100.0}, {.x = 570.0, .y = 900.0}); };
        const auto beside_bar = [](Place at) static { return inside(at, {.x = 730.0, .y = 100.0}, {.x = 1070.0, .y = 900.0}); };
        const auto red = shot.median(texels, 0U, middle_of_bar);
        const auto green = shot.median(texels, 1U, middle_of_bar);
        CHECK(red > 0.2);
        CHECK(red > 5.0 * green);
        CHECK(shot.median(texels, 1U, beside_bar) > 5.0 * green);
    }
}

TEST_CASE("The base opens at one place, and what has opened stays open", "[gpu][film]") {
    @autoreleasepool {
        const Shot shot{imaging_film_burn_stuck_frame};
        const auto picture = shot.scene([](Place at) static { return inside(at, {.x = -400.0, .y = -900.0}, {.x = 1600.0, .y = 200.0}) ? clear_film : black_film; });
        const auto holes = std::array{19.0, 22.0, 28.0} | std::views::transform([&](double seconds) { return opened(shot.seen(seconds, picture)); }) | std::ranges::to<std::vector>();
        CHECK(std::ranges::all_of(holes, [](const std::vector<bool>& hole) static { return pieces(hole) == 1; }));
        CHECK(std::ranges::all_of(holes | std::views::adjacent<2>, [](const auto& pair) static {
            const auto& [earlier, later] = pair;
            return std::ranges::all_of(std::views::zip(earlier, later), [](const auto& texel) static { return !std::get<0>(texel) || std::get<1>(texel); });
        }));
        CHECK(area(holes.front()) > 0.0);
    }
}

TEST_CASE("Two photographs under one lamp burn into two outlines", "[gpu][film]") {
    @autoreleasepool {
        const Shot shot{imaging_film_burn_stuck_frame};
        const auto burnt = [&](Place low, Place high) { return opened(shot.seen(24.0, shot.scene([=](Place at) { return inside(at, low, high) ? clear_film : black_film; }))); };
        const auto first = burnt({.x = -200.0, .y = -600.0}, {.x = 800.0, .y = 1200.0});
        const auto second = burnt({.x = -2900.0, .y = 400.0}, {.x = 2900.0, .y = 2100.0});
        const auto counted = [&](auto joined) {
            return static_cast<double>(std::ranges::count_if(std::views::zip(first, second), [&](const auto& texel) { return std::invoke(joined, std::get<0>(texel), std::get<1>(texel)); }));
        };
        CHECK(counted(std::not_equal_to{}) > 0.08 * counted(std::logical_or{}));
    }
}

TEST_CASE("Base cleared of its emulsion is white first and browns in its middle last", "[gpu][film]") {
    @autoreleasepool {
        const auto& burn = imaging_film_burn_cleared_emulsion;
        const Shot shot{burn};
        const auto picture = shot.scene([](Place) static { return 0.4; });
        const auto yellowness = [&](double seconds, double nearest, double furthest) {
            const auto texels = shot.seen(seconds, picture);
            const auto within = [&](Place at) { return apart(at, burn.lamp.center) >= nearest && apart(at, burn.lamp.center) < furthest; };
            return shot.median(texels, 0U, within) / shot.median(texels, 2U, within);
        };
        const auto fresh = yellowness(1.9, 0.0, 300.0);
        const auto middle = yellowness(3.5, 0.0, 300.0);
        CHECK(fresh < 1.5);
        CHECK(middle > 1.3 * fresh);
        CHECK(yellowness(3.5, 1200.0, 1700.0) > 1.2 * middle);
    }
}

TEST_CASE("A picture of a burn is the same whether the shot was played to it or sought", "[gpu][film]") {
    @autoreleasepool {
        const Shot shot{imaging_film_burn_stuck_frame};
        const auto picture = shot.scene([](Place at) static { return at.y < 300.0 ? clear_film : black_film; });
        constexpr std::array times{0.4, 0.45, 2.0, 2.05, 7.3, 14.0, 17.0, 17.01};
        const auto played = shot.played(times, picture);
        const auto sought = shot.seen(times.back(), picture);
        const auto furthest = std::ranges::fold_left(std::views::zip(played, sought), 0.0F, [](float most, const auto& pair) static {
            const auto& [one, other] = pair;
            return std::ranges::fold_left(std::views::indices(one.size()), most, [&](float held, std::size_t lane) { return std::max(held, std::abs(one[lane] - other[lane])); });
        });
        CHECK(furthest < 1e-5F);
    }
}

TEST_CASE("A stuck strip creeps on under a lamp whose burn stays where it is", "[gpu][film]") {
    @autoreleasepool {
        constexpr double steepness = 1e-4;
        Shot shot{imaging_film_burn_stuck_frame};
        const auto ramp = shot.scene([](Place at) static { return 0.3 + steepness * at.y; });
        const auto black = shot.scene([](Place) static { return black_film; });
        const auto still = opened(shot.seen(24.0, black));
        shot.burning.stop.crawl = 900.0F;
        shot.burning.stop.settling = 1.0F;
        const auto far_from_lamp = [](Place at) static { return at.x < -2500.0 && std::abs(at.y) < 60.0; };
        const auto crept = 900.0 * (1.0 - std::exp(-1.0));
        CHECK_THAT(shot.median(shot.seen(1.0, ramp), 1U, far_from_lamp), Catch::Matchers::WithinAbs(0.3 + steepness * crept, 2e-3));
        CHECK(opened(shot.seen(24.0, black)) == still);
    }
}

TEST_CASE("A hole leaves with the strip once the film runs on", "[gpu][film]") {
    @autoreleasepool {
        auto gauge = film_gauge_super8;
        gauge.pitch = 1200.0F;
        Shot shot{imaging_film_burn_stuck_frame, gauge};
        shot.burning.stop.length = 24.0F;
        const auto picture = shot.scene([](Place) static { return black_film; });
        const auto middle = [&](double seconds, std::int32_t index) {
            shot.burning.frame.index = index;
            const auto hole = opened(shot.seen(seconds, picture));
            const auto sum = std::ranges::fold_left(std::views::indices(hole.size()), 0.0, [&](double held, std::size_t at) { return held + (hole[at] ? shot.place(at).y : 0.0); });
            return sum / area(hole);
        };
        CHECK_THAT(middle(24.0, 0) - middle(24.5, 1), Catch::Matchers::WithinAbs(double{shot.burning.frame.gauge.pitch}, 0.5 * double{shot.burning.frame.pixel}));
    }
}

}
