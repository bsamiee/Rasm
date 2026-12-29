#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <expected>
#include <memory>
#include <random>
#include <string>
#include <utility>
#include <vector>

#include "bench/results.hxx"
#include "bench/runner.hxx"
#include "graphics/denoising/denoising.h"
#include "metal/buffer.hxx"
#include "metal/compute.hxx"
#include "metal/runner.hxx"

namespace bench {

namespace {

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto cleaned(benchmark::State& state, denoising_quality quality) -> void {
    @autoreleasepool {
        constexpr auto level = 0.5F;
        constexpr auto spread = 0.25F;
        const auto extent = extent_of(state);
        const bool copied = state.range(2) != 0;
        const auto detail = [](test::metal::Compute_error error) static { return std::move(error.detail); };
        const auto variance = test::metal::default_device().transform_error(detail).and_then([&](id<MTLDevice> device) {
            const auto linear = [&] {
                MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:extent.width height:extent.height mipmapped:NO];
                descriptor.storageMode = MTLStorageModeShared;
                descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
                const auto row = extent.width * sizeof(Texel);
                return [[device newBufferWithLength:row * extent.height options:MTLResourceStorageModeShared] newTextureWithDescriptor:descriptor offset:0U bytesPerRow:row];
            };
            const auto plane = [&] { return copied ? extent.texture(device) : linear(); };
            const id<MTLCommandQueue> queue = [device newCommandQueue];
            const auto [image, albedo, normal, output] = std::array{plane(), plane(), plane(), plane()};
            const auto process = [&] {
                std::unique_ptr<denoising_filter, std::constant_wrapper<denoising_filter_destroy>> filter{};
                std::mt19937 engine{extent.width};
                std::uniform_real_distribution<float> light{level - spread, level + spread};
                test::metal::write_texels(image, test::metal::sampled(extent.width, extent.height, [&](std::uint32_t, std::uint32_t) {
                    const auto drawn = light(engine);
                    return Texel::of(drawn, drawn, drawn);
                }));
                test::metal::write_texels(albedo, std::vector(extent.pixels(), Texel::of(level, level, level)));
                test::metal::write_texels(normal, std::vector(extent.pixels(), Texel::of(0, 0, 1)));
                return call<denoising_filter_create>(queue, std::out_ptr(filter))
                    .and_then([&] {
                        const denoising_request request{.image = image, .output = output, .albedo = albedo, .normal = normal, .quality = quality, .guides = denoising_guides_clean};
                        return measure(state, [&] { return call<denoising_filter_execute>(filter.get(), &request); });
                    })
                    .transform([&] {
                        const auto texels = test::metal::texels<Texel>(output);
                        const auto error = [](double sum, const Texel& texel) static {
                            const auto strayed = static_cast<double>(float{texel.lanes[1]} - level);
                            return sum + strayed * strayed;
                        };
                        return std::ranges::fold_left(texels, 0.0, error) / static_cast<double>(texels.size());
                    });
            };
            return queue != nil && image != nil && albedo != nil && normal != nil && output != nil ? process()
                                                                                                   : std::expected<double, std::string>{std::unexpect, "Cannot allocate denoising resources"};
        });
        constexpr auto given = double{spread} * double{spread} / 3.0;
        verify(state, variance && *variance < 0.25 * given, variance.error_or("The noise stayed in the picture"));
    }
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_benchmarks() -> void {
    record_gpu_context();
    const auto add = [](const char* name, denoising_quality quality, Extent extent) static {
        benchmark::RegisterBenchmark(name, cleaned, quality)
            ->ArgNames({"width", "height", "copied"})
            ->Args({extent.width, extent.height, 0})
            ->Args({extent.width, extent.height, 1})
            ->UseRealTime()
            ->Unit(benchmark::kMillisecond);
    };
    add("denoising/view", denoising_quality_fast, {.width = 1920U, .height = 1080U});
    add("denoising/still", denoising_quality_high, {.width = 7680U, .height = 4320U});
}

}
