#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <ranges>
#include <span>

#include "metal/image.hpp"
#include "plans.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/video/paths.h"
}

namespace imaging {

namespace {

// --- [FIXTURES] ------------------------------------------------------------------------

auto shown(const Image& image, id<MTLTexture> picture, const Video_path& path) -> Read_role {
    return run_plan(
        image,
        [&](const scheduling_request* request, void* storage, std::size_t size) { return imaging_video_plan(&path, request, storage, size, nullptr); },
        {{video_role_picture, picture}},
        video_role_shown);
}

auto through(const Video_standard& standard, Video_wiring wiring) -> Video_path {
    Video_path path{.standard = standard, .receiver = video_receiver_pal, .seed = 1U};
    path.links[0] = {.channel = {.wiring = wiring}, .copies = 1U};
    path.receiver.gamma = standard.gamma;
    return path;
}

auto edge_of(const Read_role& read, NSUInteger row) -> double {
    const auto line = std::span{read.pixels}.subspan(row * read.width, read.width);
    const auto found = std::ranges::find_if(line, [](const std::array<float, 4>& pixel) static { return pixel[1] > 0.25F; });
    return static_cast<double>(std::ranges::distance(line.begin(), found)) / static_cast<double>(read.width);
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Every color system and wiring returns a flat color it was sent", "[native][gpu][media]") {
    const auto standard = GENERATE(video_standard_ntsc, video_standard_nes, video_standard_pal, video_standard_secam);
    const auto wiring = GENERATE(video_wiring_composite, video_wiring_separate, video_wiring_component);
    const auto color = GENERATE(std::array{0.5F, 0.5F, 0.5F, 1.0F}, std::array{0.5F, 0.2F, 0.1F, 1.0F}, std::array{0.1F, 0.25F, 0.5F, 1.0F});
    CAPTURE(standard.carrier.system, standard.raster.lines, wiring, color);
    with_image(64U, 48U, [&](const Image& image) {
        const auto read = shown(image, image.solid(color), through(standard, wiring));
        const auto middle = std::span{read.pixels}.subspan((read.pixels.size() / 2U) + (read.width / 2U), 1U).front();
        CHECK_THAT(std::span{color}.first<3>(), Catch::Matchers::RangeEquals(std::span{middle}.first<3>(), test::Tolerance{0.02}));
    });
}

TEST_CASE("A deck whose heads disagree bends the top of the picture and leaves the rest upright", "[native][gpu][media]") {
    with_image(64U, 48U, [](const Image& image) {
        const auto picture = image.plane(64U, 48U, [](NSUInteger x, NSUInteger) static { return x < 32U ? std::array{0.0F, 0.0F, 0.0F, 1.0F} : std::array{1.0F, 1.0F, 1.0F, 1.0F}; });
        auto path = through(video_standard_ntsc_progressive, video_wiring_component);
        path.receiver.flywheel = 30.0F;
        path.links[0].tape = {.band = video_tape_vhs.band, .transport = {.head_step = 1.2e-5F}, .deviation = video_tape_vhs.deviation};
        const auto read = shown(image, picture, path);
        CHECK(std::abs(edge_of(read, 0U) - edge_of(read, 200U)) > 0.02);
        CHECK(std::abs(edge_of(read, 120U) - edge_of(read, 200U)) < 0.01);
    });
}

}
