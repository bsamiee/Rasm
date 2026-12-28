#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <ranges>
#include <span>
#include <vector>

#include "metal/compute_harness.hpp"

extern "C" {
#include "graphics/imaging/film/frame.h"
#include "graphics/imaging/film/presets.h"
}

namespace {

using Catch::Matchers::WithinAbs;
using test::metal::checked;

// --- [VALUES] --------------------------------------------------------------------------

constexpr float pace = 0.7F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Strip {
    Film_gauge negative;
    Film_gauge gauge;
    float enlargement;
    double wide;
    double pitch;
    bool sideways;
};

// --- [FIXTURES] ------------------------------------------------------------------------

auto probed(std::span<const Film_frame> frames, std::span<const packed_float2> places, float period) -> std::vector<std::array<float, 4>> {
    @autoreleasepool {
        const auto gpu = checked(test::metal::Compute_harness::open());
        const auto output = checked(gpu.buffer(frames.size() * sizeof(std::array<float, 4>)));
        const std::array steps{test::metal::Step{test::metal::Dispatch{
            .entry = "film_frame_probe",
            .grid = MTLSizeMake(frames.size(), 1, 1),
            .buffers = {
                {.buffer = output},
                {.index = 1, .buffer = checked(gpu.upload(frames))},
                {.index = 2, .buffer = checked(gpu.upload(places))},
                {.index = 3, .buffer = checked(gpu.upload(std::views::single(period)))},
                {.index = 4, .buffer = checked(gpu.upload(std::views::single(pace)))}
            }
        }}};
        return checked(gpu.run(steps).and_then([&](const auto&) { return gpu.read<std::array<float, 4>>(output); }));
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A place on the film is found again at every resolution, far down the strip and before its first frame", "[gpu][film]") {
    const auto strip = GENERATE(Strip{film_gauge_super8, film_gauge_super8, 1, 5790, 4234, false},
        Strip{film_gauge_super16, film_gauge_super16, 1, 12520, 7620, false},
        Strip{film_gauge_super35, film_gauge_super35, 1, 24890, 19000, false},
        Strip{film_gauge_vistavision, film_gauge_vistavision, 1, 37720, 38000, true},
        Strip{film_gauge_large65, film_gauge_large65, 1, 52480, 23750, false},
        Strip{film_gauge_vistavision, film_gauge_academy35, 0.5F, 18860, 19000, false});
    const auto index = GENERATE(-100'001, -1, 0, 100'000);
    constexpr float period = 1536;
    constexpr std::array widths{480U, 7680U};
    constexpr double right = 0.3 - 0.5;
    constexpr double down = 0.6 - 0.5;
    constexpr double aspect = 7.0 / 16;
    const auto frames = widths | std::views::transform([&](std::uint32_t width) {
        auto frame = imaging_film_frame_printed(film_frame_shown(strip.negative, width, width / 16U * 7U, 0), strip.gauge, strip.enlargement);
        frame.index = index;
        return frame;
    }) | std::ranges::to<std::vector>();
    const auto places = widths
                        | std::views::transform([](std::uint32_t width) static { return packed_float2{static_cast<float>((right + 0.5) * width), static_cast<float>((down + 0.5) * width * aspect)}; })
                        | std::ranges::to<std::vector>();
    const double across = strip.sideways ? -down * aspect * strip.wide : right * strip.wide;
    const double along = index * strip.pitch + (strip.sideways ? right : down * aspect) * strip.wide;
    std::ranges::for_each(probed(frames, places, period), [&](const std::array<float, 4>& found) {
        CAPTURE(strip.pitch, strip.sideways, index, found);
        CHECK_THAT(found[0], WithinAbs(across, 0.02));
        CHECK_THAT(double{found[1]} + double{found[2]} * double{period}, WithinAbs(along, 0.02));
    });
}

TEST_CASE("A host and a shader read the same drift of the film, whichever way it runs", "[gpu][film]") {
    const auto rate = GENERATE(23.976F, 18.0F, -24.0F);
    const auto frames = std::to_array<std::int32_t>({-10'000'001, -1, 0, 17, 100'000, 10'000'003})
                        | std::views::transform([&](std::int32_t index) { return Film_frame{.gauge = {.rate = rate}, .stage = film_stage_code_camera, .index = index, .reel = 3, .pixel = 1}; })
                        | std::ranges::to<std::vector>();
    const std::vector<packed_float2> middle(frames.size());
    std::ranges::for_each(std::views::zip(frames, probed(frames, middle, 1)), [&](const auto& pair) {
        const auto& [frame, seen] = pair;
        CAPTURE(rate, frame.index);
        CHECK_THAT(seen[3], WithinAbs(double{imaging_film_drift(frame, 7, pace)}, 2e-6));
    });
}

TEST_CASE("Film shows one frame for the whole of its time, forward, backward and before the start", "[film]") {
    const auto [rate, frames, index] = GENERATE(table<float, double, std::int32_t>(
        {{24.0F, 100'000.0, 100'000}, {24.0F, 100'000.9, 100'000}, {24.0F, -0.5, -1}, {-24.0F, 0.9, 0}, {-24.0F, 1.0, -1}, {-18.0F, 100'000.5, -100'000}, {-24.0F, -0.5, 1}}));
    CAPTURE(rate, frames);
    CHECK(film_frame_index({.rate = rate}, frames / std::abs(double{rate})) == index);
}

TEST_CASE("Film stuck in the gate creeps on ever slower and rests, and runs on from the frame that stood", "[film]") {
    constexpr imaging_film_stop stop{.start = 2.0F, .length = 6.0F, .crawl = 1200.0F, .settling = 1.25F};
    const auto [seconds, stood, crawled] = GENERATE(table<double, double, double>({{0.0, 0.0, 0.0}, {2.0, 0.0, 0.0}, {3.25, 1.25, 948.18}, {8.0, 6.0, 1487.66}, {100.0, 6.0, 1487.66}}));
    CAPTURE(seconds);
    CHECK_THAT(imaging_film_stood(stop, seconds), WithinAbs(stood, 1e-9));
    CHECK_THAT(double{imaging_film_crawled(stop, seconds)}, WithinAbs(crawled, 0.01));
    CHECK(film_frame_index(film_gauge_super8, seconds - imaging_film_stood(stop, seconds)) == static_cast<std::int32_t>(18.0 * (seconds - stood)));
}

}
