#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <limits>
#include <memory>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/reconstruction/frames.h"
#include "metal/compute_harness.hpp"

namespace {

using test::metal::checked;

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Noisy layers of light converge to their means as the exposure falls or rises beside a lamp, and the albedo keeps every edge", "[gpu][reconstruction]") {
    constexpr std::size_t side = 64U;
    constexpr std::size_t frames = 8U;
    constexpr std::array light{2.0F, 1.0F, 0.5F};
    constexpr float lamp = 800.0F;
    const bool paired = GENERATE(false, true);
    const bool rising = GENERATE(false, true);
    CAPTURE(paired, rising);
    @autoreleasepool {
        const auto gpu = checked(test::metal::Compute_harness::open({}));
        const id<MTLCommandQueue> queue = [gpu.device() newCommandQueue];
        const auto plane = [&](MTLPixelFormat format, auto sample) {
            const auto pixels = std::views::indices(side * side) | std::views::transform(sample) | std::ranges::to<std::vector>();
            return checked(gpu.texture(MTLSizeMake(side, side, 1U), format, MTLTextureUsageShaderRead, std::as_bytes(std::span{pixels})));
        };
        const auto reflected = [](std::size_t at) static { return (at % side / 4U + at / side / 4U) % 2U == 0U ? 0.1F : 0.8F; };
        const auto lit = [](std::size_t at) static { return at % side < side / 8U && at / side < side / 8U; };
        const auto noise = [](std::size_t at, std::size_t draw) static {
            const auto hashed = (at * 2'654'435'761U ^ draw * 40'503U) * 2'246'822'519U;
            return static_cast<float>(hashed >> 8U & 1'023U) / 1'023.0F * 2.0F;
        };
        const auto albedo = plane(MTLPixelFormatRGBA32Float, [&](std::size_t at) { return std::array<float, 4>{reflected(at), reflected(at), reflected(at), 1.0F}; });
        const auto depth = plane(MTLPixelFormatR32Float, [](std::size_t at) static { return at < side ? std::numeric_limits<float>::infinity() : 5.0F; });
        const auto normal = plane(MTLPixelFormatRGBA32Float, [&](std::size_t at) { return lit(at) ? std::array<float, 4>{0.0F, 1.0F, 0.0F, 0.0F} : std::array<float, 4>{0.0F, 0.0F, 1.0F, 0.0F}; });
        const id<MTLTexture> output = checked(gpu.texture(MTLSizeMake(side, side, 1U), MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite));
        std::unique_ptr<reconstruction_light_filter, std::constant_wrapper<reconstruction_light_filter_destroy>> filter;
        REQUIRE(reconstruction_light_filter_create(gpu.device(), std::out_ptr(filter), nullptr) == scheduling_status_done);
        REQUIRE(filter != nullptr);
        std::ranges::for_each(std::views::indices(frames), [&](std::size_t frame) {
            const auto noisy = [&](std::size_t layer, auto reflectance) {
                return plane(MTLPixelFormatRGBA32Float, [&](std::size_t at) {
                    const auto scale = reflectance(at) * noise(at, frame + layer * frames) * (lit(at) ? lamp : 1.0F);
                    return std::array<float, 4>{light[0] * scale, light[1] * scale, light[2] * scale, 1.0F};
                });
            };
            const auto diffuse = noisy(0U, reflected);
            const auto specular = noisy(1U, [](std::size_t) static { return 1.0F; });
            const id<MTLCommandBuffer> commands = [queue commandBuffer];
            const reconstruction_light request{
                .diffuse = {.light = diffuse, .albedo = albedo},
                .specular = {.light = paired ? specular : nil, .albedo = nil},
                .depth = depth,
                .normal = normal,
                .motion = nil,
                .output = output,
                .input_scale = (frame < frames / 2U) == rising ? 0.0625F : 0.25F,
                .depth_tolerance = 0.01F,
                .normal_exponent = 128.0F,
                .luminance_tolerance = 4.0F,
                .renewal = 0.0F,
                .rounds = 4U,
                .reset = 0U
            };
            REQUIRE(reconstruction_light_filter_encode(filter.get(), &request, commands, nullptr, nullptr) == scheduling_status_done);
            [commands commit];
            [commands waitUntilCompleted];
            REQUIRE(commands.status == MTLCommandBufferStatusCompleted);
        });
        const auto result = checked(gpu.read_texture<std::array<float, 4>>(output));
        CHECK(std::ranges::all_of(result, [](const auto& texel) static { return std::ranges::all_of(texel, [](float value) static { return std::isfinite(value); }); }));
        std::ranges::for_each(std::views::indices(result.size()) | std::views::filter([&](std::size_t at) { return !lit(at); }), [&](std::size_t at) {
            CAPTURE(at % side, at / side);
            CHECK(std::abs(result[at][3] - 1.0F) < 1.0e-3F);
            std::ranges::for_each(
                std::views::indices(light.size()), [&](std::size_t channel) { CHECK(std::abs(result[at][channel] / ((reflected(at) + (paired ? 1.0F : 0.0F)) * light[channel]) - 1.0F) < 0.2F); });
        });
    }
}

}
