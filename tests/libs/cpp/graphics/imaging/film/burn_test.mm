#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <iterator>
#include <ranges>
#include <vector>

#include "metal/operation.hpp"

extern "C" {
#include "graphics/imaging/film/burn.h"
#include "graphics/imaging/film/frame.h"
#include "graphics/imaging/film/photograph.h"
#include "graphics/imaging/film/presets.h"
}

namespace imaging {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Place {
    double x;
    double y;

    auto within(Place low, Place high) const -> bool { return x > low.x && x < high.x && y > low.y && y < high.y; }
};

struct Shot {
    static constexpr std::uint32_t width = 240U;
    static constexpr std::uint32_t height = 166U;

    test::metal::Operation_stage stage{width, height};
    Film_gauge gauge = film_gauge_super8;
    imaging_film_stop stop{};

    auto pixel() const -> double { return double{gauge.picture.x} / width; }

    auto place(std::size_t texel) const -> Place {
        return {.x = (static_cast<double>(texel % width) + 0.5 - 0.5 * width) * pixel(), .y = (static_cast<double>(texel / width) + 0.5 - 0.5 * height) * pixel()};
    }

    auto scene(std::regular_invocable<Place> auto light) const -> id<MTLTexture> {
        return stage.plane([&](std::uint32_t x, std::uint32_t y) {
            const auto level = static_cast<float>(std::invoke(light, place(std::size_t{y} * width + x)));
            return std::array{level, level, level, 1.0F};
        });
    }

    auto seen(double seconds, id<MTLTexture> picture) const -> std::vector<std::array<float, 4>> {
        const auto burning = imaging_film_burning_shown(imaging_film_burn_stuck_frame, stop, gauge, width, height, seconds);
        return stage.picture(imaging_film_burn_plan, burning, imaging_film_burn_role_transmitted, {{.role = imaging_film_burn_role_picture, .object = picture}});
    }

    auto opened(double seconds, id<MTLTexture> picture) const -> std::vector<bool> {
        return seen(seconds, picture) | std::views::transform([](const std::array<float, 4>& texel) static { return texel[3] < 0.5F; }) | std::ranges::to<std::vector>();
    }
};

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr double black_film = 0.0016;
constexpr double clear_film = 0.6;

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A bar across a lit window stays red and dark between its panes until the emulsion melts", "[gpu][film]") {
    const auto seconds = GENERATE(5.0, 8.0);
    CAPTURE(seconds);
    @autoreleasepool {
        const Shot shot{};
        const auto window = [](Place at) static { return at.within({.x = -700.0, .y = -500.0}, {.x = 1500.0, .y = 1500.0}) && !at.within({.x = 150.0, .y = -500.0}, {.x = 650.0, .y = 1500.0}); };
        const auto texels = shot.seen(seconds, shot.scene([&](Place at) { return window(at) ? clear_film : black_film; }));
        const auto median = [&](std::size_t lane, double left, double right) {
            auto held = std::views::indices(texels.size())
                        | std::views::filter([&](std::size_t at) { return shot.place(at).within({.x = left, .y = 100.0}, {.x = right, .y = 900.0}); })
                        | std::views::transform([&](std::size_t at) { return texels[at][lane]; })
                        | std::ranges::to<std::vector>();
            const auto middle = std::ranges::next(held.begin(), std::ranges::ssize(held) / 2);
            std::ranges::nth_element(held, middle);
            return double{*middle};
        };
        const auto red = median(0U, 230.0, 570.0);
        const auto green = median(1U, 230.0, 570.0);
        CHECK(red > 0.2);
        CHECK(red > 5.0 * green);
        CHECK(median(1U, 730.0, 1070.0) > 5.0 * green);
    }
}

TEST_CASE("A stuck strip shows its picture as it is, creeps on under a lamp whose burn stays where it is, and closes no hole again", "[gpu][film]") {
    @autoreleasepool {
        constexpr std::size_t far_from_lamp = 83U * Shot::width + 12U;
        const auto ramp = [](double y) static { return 0.3 + 1e-4 * y; };
        Shot shot{};
        const auto graded = shot.scene([&](Place at) { return ramp(at.y); });
        const auto black = shot.scene([](Place) static { return black_film; });
        const auto intact = shot.seen(0.0, graded);
        const auto early = shot.opened(19.0, black);
        const auto late = shot.opened(24.0, black);
        CHECK(std::ranges::all_of(std::views::indices(intact.size()), [&](std::size_t at) { return std::abs(double{intact[at][1]} - ramp(shot.place(at).y)) < 2e-3 && intact[at][3] > 0.999F; }));
        CHECK(std::ranges::contains(early, true));
        CHECK(std::ranges::all_of(std::views::zip(early, late), [](const auto& texel) static { return !std::get<0>(texel) || std::get<1>(texel); }));
        shot.stop = {.crawl = 900.0F, .settling = 1.0F};
        const auto crept = 900.0 * (1.0 - std::exp(-1.0));
        CHECK_THAT(double{shot.seen(1.0, graded)[far_from_lamp][1]}, Catch::Matchers::WithinAbs(ramp(shot.place(far_from_lamp).y + crept), 2e-3));
        CHECK(shot.opened(24.0, black) == late);
    }
}

TEST_CASE("A hole leaves with the strip by one pitch a frame once the film runs on", "[gpu][film]") {
    @autoreleasepool {
        Shot shot{.stop = {.length = 24.0F}};
        shot.gauge.pitch = 1200.0F;
        const auto black = shot.scene([](Place) static { return black_film; });
        const auto middle = [&](double seconds) {
            const auto hole = shot.opened(seconds, black);
            const auto sum = std::ranges::fold_left(std::views::indices(hole.size()), 0.0, [&](double held, std::size_t at) { return held + (hole[at] ? shot.place(at).y : 0.0); });
            return sum / static_cast<double>(std::ranges::count(hole, true));
        };
        const auto next_frame = 24.0 + 1.5 / double{shot.gauge.rate};
        CHECK_THAT(middle(24.0) - middle(next_frame), Catch::Matchers::WithinAbs(double{shot.gauge.pitch}, 0.5 * shot.pixel()));
    }
}

}
