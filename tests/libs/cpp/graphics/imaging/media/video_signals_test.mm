#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <cmath>
#include <string>
#include <tuple>
#include <vector>

#include "metal/image.hpp"
#include "relief/passes.hpp"

extern "C" {
#include "graphics/imaging/media/video_signals.h"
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
        std::vector<test::metal::Texture_binding> textures{{.index = 0U, .texture = output}};
        for (const auto read : reads) {
            textures.push_back({.index = textures.size(), .texture = read});
        }
        steps.push_back(step(std::move(entry), grid, std::move(textures), {record}));
        return output;
    };
    const auto whole = image.extent;
    const auto scanned = then("video_scan", {picture}, whole);
    const bool sequential = path.raster.carrier.system == video_color_system_secam && path.wiring != video_wiring_component;
    const auto modulated = sequential ? then("video_phase", {then("video_frequency", {scanned}, whole)}, MTLSizeMake(1U, whole.height, 1U)) : scanned;
    const auto wires = then("video_transmit", {then("video_encode", {modulated}, whole)}, whole);
    const auto decoded = then("video_decode", {wires, then("video_demodulate", {wires}, whole)}, whole);
    return image.read(then("video_synchronize", {decoded}, whole), steps);
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Every color system and wiring returns a flat color it was sent", "[gpu][media]") {
    const auto [raster, band] = GENERATE(
        std::tuple{video_raster_ntsc, video_band_ntsc}, std::tuple{video_raster_nes, Video_band{}}, std::tuple{video_raster_pal, video_band_pal}, std::tuple{video_raster_secam, video_band_secam});
    const auto wiring = GENERATE(video_wiring_composite, video_wiring_separate, video_wiring_component);
    const auto color = GENERATE(std::array{0.5F, 0.5F, 0.5F, 1.0F}, std::array{0.5F, 0.2F, 0.1F, 1.0F}, std::array{0.1F, 0.25F, 0.5F, 1.0F});
    constexpr NSUInteger width = 920;
    constexpr NSUInteger height = 16;
    constexpr NSUInteger margin = 80;
    CAPTURE(raster.carrier.system, raster.lines, wiring, color);
    with_image(width, height, [&](const Image& image) {
        auto receiver = video_receiver_pal;
        receiver.gamma = 2.2F;
        const Video_path path{.raster = raster, .wiring = wiring, .source = band, .receiver = receiver, .seed = 1U};
        image.each_pixel(received(image, image.solid(color), path), [&](NSUInteger x, NSUInteger y, const auto& pixel) {
            if (x >= margin && x < width - margin) {
                CAPTURE(x, y);
                CHECK_THAT(pixel[0], Catch::Matchers::WithinAbs(color[0], 0.02F));
                CHECK_THAT(pixel[1], Catch::Matchers::WithinAbs(color[1], 0.02F));
                CHECK_THAT(pixel[2], Catch::Matchers::WithinAbs(color[2], 0.02F));
            }
        });
    });
}

}
