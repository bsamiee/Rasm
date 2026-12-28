#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <utility>

#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/analysis/optical_flow.h"
}

namespace imaging {

namespace {

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr Imaging_flow flow{.contrast = 0.004F, .outlier = 0.12F, .reach = 4, .tolerance = 0.5F, .relative = 0.02F, .cut = 0.25F, .steps = 6};

auto texture(NSUInteger x, NSUInteger y, std::uint32_t scene) -> std::array<float, 4> {
    const auto value = static_cast<float>((((x / 3) * 7919U + (y / 3) * 104729U + scene * 1299709U) * 2654435761U) >> 8U & 255U) / 255;
    return {value, value, value, 1};
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Optical flow finds a shift below a pixel, in changed light as well, and trusts it where both directions agree", "[gpu][analysis]") {
    constexpr NSUInteger side = 48U;
    const auto [across, down, gain] = GENERATE(table<float, float, float>({{0.0F, 0.0F, 1.0F}, {1.25F, -0.75F, 1.0F}, {-0.5F, 1.5F, 1.0F}, {0.5F, -0.25F, 1.3F}}));
    CAPTURE(across, down, gain);
    with_image(side, side, [&](const Image& image) {
        const auto shifted = [&](float x, float y, float light) {
            return image.plane(side, side, [=](NSUInteger column, NSUInteger row) {
                const auto u = static_cast<float>(column) - x;
                const auto v = static_cast<float>(row) - y;
                return std::array{
                    light * (0.5F + 0.3F * std::sin(0.45F * u + 0.2F * v)), light * (0.5F + 0.3F * std::sin(0.4F * v - 0.15F * u)), light * (0.5F + 0.2F * std::cos(0.3F * (u + v))), 1.0F
                };
            });
        };
        const auto [reference, target] = std::pair{shifted(0, 0, 1.0F), shifted(across, down, gain)};
        const auto settings = image.uniform(flow);
        const auto forward = image.plane(image.pass("imaging_flow_match", {reference, target, nil}, {settings}), side);
        const auto backward = image.plane(image.pass("imaging_flow_match", {target, reference, nil}, {settings}), side);
        const auto agreed = image.pass("imaging_flow_agreement", {forward, backward, nil}, {settings});
        image.each_pixel(agreed, [&](NSUInteger x, NSUInteger y, const auto& texel) {
            constexpr NSUInteger margin = 6U;
            const bool inner = x >= margin && y >= margin && x < side - margin && y < side - margin;
            CAPTURE(x, y, texel);
            CHECK((!inner || (std::abs(double(texel[0]) - double(across)) <= 0.1 && std::abs(double(texel[1]) - double(down)) <= 0.1 && texel[2] == 1.0F)));
        });
    });
}

TEST_CASE("A new shot leaves no confidence anywhere, and the same shot keeps it", "[gpu][analysis]") {
    constexpr NSUInteger side = 48U;
    const auto next = GENERATE(0U, 1U);
    CAPTURE(next);
    with_image(side, side, [next](const Image& image) {
        const auto [first, second] = std::pair{
            image.plane(side, side, [](NSUInteger x, NSUInteger y) static { return texture(x, y, 0U); }), image.plane(side, side, [next](NSUInteger x, NSUInteger y) { return texture(x, y, next); })
        };
        const auto settings = image.uniform(flow);
        const auto forward = image.plane(image.pass("imaging_flow_match", {first, second, nil}, {settings}), side);
        const auto backward = image.plane(image.pass("imaging_flow_match", {second, first, nil}, {settings}), side);
        const Image point{.gpu = image.gpu, .extent = MTLSizeMake(1, 1, 1)};
        const auto cut = point.pass(
            {.entry = "imaging_flow_cut",
                .buffers = {{.index = 0, .buffer = settings}},
                .textures = {{.index = 1, .texture = forward}, {.index = 2, .texture = backward}, {.index = 3, .texture = first}},
                .threadgroup = MTLSizeMake(32, 1, 1),
                .threadgroups = MTLSizeMake(1, 1, 1)});
        const auto agreed = image.pass("imaging_flow_agreement", {forward, backward, point.plane(cut, 1)}, {settings});
        CHECK(cut.front()[0] == static_cast<float>(next));
        CHECK(std::ranges::all_of(agreed, [next](const auto& texel) { return (texel[2] < 0) == (next != 0U); }));
    });
}

}
