#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/imaging/video/playback.h"
#include "graphics/imaging/video/presets.h"
#include "graphics/scheduling/plan.hpp"
#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

namespace imaging {

namespace {

using test::metal::Operation_stage;
using test::metal::Picture_size;

struct Shown {
    std::uint32_t width;
    std::vector<std::array<float, 4>> pixels;
};

// --- [FIXTURES] ------------------------------------------------------------------------

auto size_shown(const Video_path& path) -> Picture_size {
    const imaging_video video{.path = path};
    const scheduling_request request{.held = 1ULL << imaging_video_role_picture, .wanted = 1ULL << imaging_video_role_shown};
    std::vector<std::max_align_t> storage((imaging_video_plan(&video, &request, nullptr, 0U, nullptr) / sizeof(std::max_align_t)) + 1U);
    REQUIRE(imaging_video_plan(&video, &request, storage.data(), storage.size() * sizeof(std::max_align_t), nullptr) > 0U);
    const auto& plan = *static_cast<const scheduling_plan*>(__builtin_assume_aligned(storage.data(), alignof(scheduling_plan)));
    const auto resources = data::outcomes::borrowed(plan.resources, plan.resource_count);
    const auto drawn =
        std::ranges::find_if(resources, [](const scheduling_resource& resource) static { return resource.source == scheduling_source_caller && resource.role == imaging_video_role_shown; });
    REQUIRE(drawn != resources.end());
    return {.width = drawn->extent[0], .height = drawn->extent[1]};
}

auto shown(const Video_path& path, auto light) -> Shown {
    const Operation_stage stage{64U, 48U};
    const auto size = size_shown(path);
    return {.width = size.width, .pixels = stage.picture(imaging_video_plan, imaging_video{.path = path}, imaging_video_role_shown, {{imaging_video_role_picture, stage.plane(light)}}, size)};
}

auto through(const Video_standard& standard, Video_wiring wiring) -> Video_path {
    Video_path path{.standard = standard, .receiver = video_receiver_pal, .seed = 1U};
    path.links[0] = {.channel = {.wiring = wiring}, .copies = 1U};
    path.receiver.gamma = standard.gamma;
    return path;
}

auto edge_of(const Shown& read, std::size_t row) -> double {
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
    @autoreleasepool {
        const auto read = shown(through(standard, wiring), [&](std::uint32_t, std::uint32_t) { return color; });
        const auto middle = std::span{read.pixels}.subspan((read.pixels.size() / 2U) + (read.width / 2U), 1U).front();
        CHECK_THAT(std::span{color}.first<3>(), Catch::Matchers::RangeEquals(std::span{middle}.first<3>(), test::Tolerance{0.02}));
    }
}

TEST_CASE("A deck whose heads disagree bends the top of the picture and leaves the rest upright", "[native][gpu][media]") {
    @autoreleasepool {
        auto path = through(video_standard_ntsc_progressive, video_wiring_component);
        path.receiver.flywheel = 30.0F;
        path.links[0].tape = {.band = video_tape_vhs.band, .transport = {.head_step = 1.2e-5F}, .deviation = video_tape_vhs.deviation};
        const auto read = shown(path, [](std::uint32_t x, std::uint32_t) static { return x < 32U ? std::array{0.0F, 0.0F, 0.0F, 1.0F} : std::array{1.0F, 1.0F, 1.0F, 1.0F}; });
        CHECK(std::abs(edge_of(read, 0U) - edge_of(read, 200U)) > 0.02);
        CHECK(std::abs(edge_of(read, 120U) - edge_of(read, 200U)) < 0.01);
    }
}

}
