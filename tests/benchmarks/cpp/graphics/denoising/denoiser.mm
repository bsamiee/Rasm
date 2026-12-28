#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <algorithm>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <random>
#include <ranges>
#include <string>
#include <utility>

#include "bench/results.hxx"
#include "bench/runner.hxx"
#include "graphics/denoising/denoising.h"
#include "metal/runner.hxx"

namespace bench {

namespace {

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto plane_of(id<MTLDevice> device, Extent extent, bool copied) -> id<MTLTexture> _Nullable {
    MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:extent.width height:extent.height mipmapped:NO];
    descriptor.storageMode = MTLStorageModeShared;
    descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    const auto row = extent.width * sizeof(Texel);
    return copied ? picture_of(device, extent) : [[device newBufferWithLength:row * extent.height options:MTLResourceStorageModeShared] newTextureWithDescriptor:descriptor offset:0U bytesPerRow:row];
}

auto cleaned(benchmark::State& state, denoising_quality quality) -> void {
    @autoreleasepool {
        constexpr auto level = 0.5F;
        constexpr auto spread = 0.25F;
        const auto extent = extent_of(state);
        const bool copied = state.range(2) != 0;
        const auto cleaned_on = [&](id<MTLDevice> device) {
            std::mt19937 engine{extent.width};
            std::uniform_real_distribution<float> light{level - spread, level + spread};
            const auto drawn_on = [&](const std::function<Texel(std::uint32_t, std::uint32_t)>& texel) {
                const id<MTLTexture> plane = plane_of(device, extent, copied);
                write_texels(plane, texel);
                return plane;
            };
            const auto even = [&](Texel paint) { return drawn_on([paint](std::uint32_t, std::uint32_t) { return paint; }); };
            const id<MTLTexture> image = drawn_on([&](std::uint32_t, std::uint32_t) {
                const auto drawn = light(engine);
                return Texel::of(drawn, drawn, drawn);
            });
            const id<MTLTexture> albedo = even(Texel::of(level, level, level));
            const id<MTLTexture> normal = even(Texel::of(0, 0, 1));
            const id<MTLTexture> output = plane_of(device, extent, copied);
            const denoising_request request{
                .image = image,
                .output = output,
                .albedo = albedo,
                .normal = normal,
                .kind = denoising_kind_beauty,
                .quality = quality,
                .encoding = denoising_encoding_hdr,
                .guides = denoising_guides_clean
            };
            std::unique_ptr<denoising_filter, std::constant_wrapper<denoising_filter_destroy>> filter{};
            const id<MTLCommandQueue> queue = [device newCommandQueue];
            const auto opened = queue != nil && image != nil && output != nil && albedo != nil && normal != nil
                                    ? call<denoising_filter_create>(queue, std::out_ptr(filter))
                                    : std::expected<void, std::string>{std::unexpect, "Cannot allocate denoising resources"};
            return opened.and_then([&] { return measure(state, [&] { return call<denoising_filter_execute>(filter.get(), &request); }); }).transform([&] {
                const auto texels = texels_of(output);
                return std::ranges::fold_left(texels | std::views::transform([](const Texel& texel) static {
                    const auto strayed = static_cast<double>(float{texel.lanes[1]} - level);
                    return strayed * strayed;
                }),
                           0.0,
                           std::plus{})
                       / static_cast<double>(texels.size());
            });
        };
        const id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        const auto variance = device != nil ? cleaned_on(device) : std::expected<double, std::string>{std::unexpect, "Cannot find a Metal device"};
        constexpr auto given = double{spread} * double{spread} / 3.0;
        verify(state, variance.value_or(std::numeric_limits<double>::infinity()) < 0.25 * given, variance.error_or("The noise stayed in the picture"));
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
