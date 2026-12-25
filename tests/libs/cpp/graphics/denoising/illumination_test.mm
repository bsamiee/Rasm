#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/denoising/denoiser.h"
#include "metal/compute_harness.hpp"

namespace {

using test::metal::checked;

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Filtered light converges to its mean while the albedo keeps every edge", "[gpu][abi]") {
    constexpr std::size_t side = 64U;
    constexpr std::size_t frames = 8U;
    constexpr std::array light{2.0F, 1.0F, 0.5F};
    using Pixel = std::array<float, 4>;
    @autoreleasepool {
        const auto gpu = checked(test::metal::Compute_harness::open());
        const id<MTLCommandQueue> queue = [gpu.device() newCommandQueue];
        const auto plane = [&](auto sample) {
            const auto pixels = std::views::indices(side * side) | std::views::transform(sample) | std::ranges::to<std::vector>();
            return checked(gpu.texture(MTLSizeMake(side, side, 1U), MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead, std::as_bytes(std::span{pixels})));
        };
        const auto reflected = [](std::size_t at) static { return (at % side / 4U + at / side / 4U) % 2U == 0U ? 0.1F : 0.8F; };
        const auto noise = [](std::size_t at, std::size_t frame) static {
            const auto hashed = (at * 2'654'435'761U ^ frame * 40'503U) * 2'246'822'519U;
            return static_cast<float>(hashed >> 8U & 1'023U) / 1'023.0F * 2.0F;
        };
        const auto albedo = plane([&](std::size_t at) { return Pixel{reflected(at), reflected(at), reflected(at), 1.0F}; });
        const auto depth = plane([](std::size_t) static { return Pixel{5.0F, 0.0F, 0.0F, 0.0F}; });
        const auto normal = plane([](std::size_t) static { return Pixel{0.0F, 0.0F, 1.0F, 0.0F}; });
        const id<MTLTexture> output = checked(gpu.texture(MTLSizeMake(side, side, 1U), MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite));
        const std::unique_ptr<metal_illumination_filter, std::constant_wrapper<metal_illumination_filter_destroy>> filter{
            metal_illumination_filter_create((__bridge void*)gpu.device(), nullptr)};
        REQUIRE(filter != nullptr);
        std::ranges::for_each(std::views::indices(frames), [&](std::size_t frame) {
            const auto noisy = plane([&](std::size_t at) {
                const auto scale = reflected(at) * noise(at, frame);
                return Pixel{light[0] * scale, light[1] * scale, light[2] * scale, 1.0F};
            });
            const id<MTLCommandBuffer> commands = [queue commandBuffer];
            const metal_illumination_request request{.commands = (__bridge void*)commands,
                .layers = {{.light = (__bridge void*)noisy, .albedo = (__bridge void*)albedo}, {}},
                .linear_depth = (__bridge void*)depth,
                .normal = (__bridge void*)normal,
                .pixels_moved = nullptr,
                .output = (__bridge void*)output,
                .renewal = 0.0F,
                .rounds = 4U};
            REQUIRE(metal_illumination_filter_encode(filter.get(), &request, nullptr) == metal_status_done);
            [commands commit];
            [commands waitUntilCompleted];
            REQUIRE(commands.status == MTLCommandBufferStatusCompleted);
        });
        const auto result = checked(gpu.read_texture<Pixel>(output));
        std::ranges::for_each(std::views::indices(result.size()), [&](std::size_t at) {
            CAPTURE(at % side, at / side);
            std::ranges::for_each(std::views::indices(light.size()), [&](std::size_t channel) { CHECK(std::abs(result[at][channel] / (reflected(at) * light[channel]) - 1.0F) < 0.2F); });
        });
    }
}

}
