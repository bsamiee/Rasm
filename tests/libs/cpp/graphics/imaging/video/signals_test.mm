#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "graphics/imaging/relief/passes.hpp"
#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/video/signals.h"
}

namespace imaging {

namespace {

// --- [FIXTURES] ------------------------------------------------------------------------

auto received(const Image& image, id<MTLTexture> picture, const Video_path& path) -> std::vector<std::array<float, 4>> {
    const Relief_passes passes{image};
    const test::metal::Buffer_binding record{.index = 0U, .buffer = image.uniform(path)};
    std::vector<Step> steps;
    const auto then = [&](std::string entry, std::vector<id<MTLTexture>> reads, MTLSize grid) {
        const auto output = passes.target();
        reads.insert(reads.begin(), output);
        const auto bind = [](NSUInteger index, id<MTLTexture> texture) static { return test::metal::Texture_binding{.index = index, .texture = texture}; };
        steps.push_back(step(std::move(entry), grid, std::views::zip_transform(bind, std::views::indices(reads.size()), reads) | std::ranges::to<std::vector>(), {record}));
        return output;
    };
    const auto whole = image.extent;
    const auto scanned = then("video_scan", {picture}, whole);
    const bool sequential = path.standard.carrier.system == video_color_system_secam && path.wiring != video_wiring_component;
    const auto modulated = sequential ? then("video_phase", {scanned}, MTLSizeMake(video_phase_lanes, whole.height, 1U)) : scanned;
    const auto wires = then("video_transmit", {then("video_encode", {modulated}, whole)}, whole);
    const auto decoded = then("video_decode", {then("video_demodulate", {wires}, whole)}, whole);
    return image.read(then("video_synchronize", {decoded}, whole), steps);
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Every color system and wiring returns a flat color it was sent", "[native][gpu][media]") {
    const auto standard = GENERATE(video_standard_ntsc, video_standard_nes, video_standard_pal, video_standard_secam);
    const auto wiring = GENERATE(video_wiring_composite, video_wiring_separate, video_wiring_component);
    const auto color = GENERATE(std::array{0.5F, 0.5F, 0.5F, 1.0F}, std::array{0.5F, 0.2F, 0.1F, 1.0F}, std::array{0.1F, 0.25F, 0.5F, 1.0F});
    constexpr NSUInteger width = 920;
    constexpr NSUInteger height = 16;
    constexpr NSUInteger margin = 80;
    CAPTURE(standard.carrier.system, standard.raster.lines, wiring, color);
    with_image(width, height, [&](const Image& image) {
        auto receiver = video_receiver_pal;
        receiver.gamma = 2.2F;
        const Video_path path{.standard = standard, .wiring = wiring, .receiver = receiver, .seed = 1U};
        image.each_pixel(received(image, image.solid(color), path), [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& pixel) {
            CAPTURE(x, y);
            CHECK((x < margin || x >= width - margin || Catch::Matchers::RangeEquals(std::span{color}.first<3>(), test::Tolerance{0.02}).match(std::span{pixel}.first<3>())));
        });
    });
}

}
