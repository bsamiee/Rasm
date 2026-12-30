#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <expected>
#include <functional>
#include <memory>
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
            const auto plane = [&] {
                return copied ? extent.texture(device) : test::metal::surface(device, test::metal::pixel_format<decltype(Texel::lanes)>, extent.width, extent.height, extent.width * sizeof(Texel));
            };
            const id<MTLCommandQueue> queue = [device newCommandQueue];
            const std::array planes{plane(), plane(), plane()};
            const auto& [image, albedo, normal] = planes;
            const bool ready = queue != nil && std::ranges::all_of(planes, [](id<MTLTexture> texture) static { return texture != nil; });
            std::unique_ptr<denoising_filter, std::constant_wrapper<denoising_filter_destroy>> filter{};
            return test::metal::present(ready ? plane() : nil, test::metal::Compute_failure::texture, "Cannot allocate denoising resources")
                .transform_error(detail)
                .and_then([&](id<MTLTexture> _Nonnull target) {
                    return call<denoising_filter_create>(queue, std::out_ptr(filter)).transform([&] { return target; });
                })
                .and_then([&](id<MTLTexture> _Nonnull target) {
                    test::metal::write_texels(image, test::metal::sampled(extent.width, extent.height, noisy(extent.width, level, spread)));
                    test::metal::write_texels(albedo, std::vector(extent.pixels(), gray(level)));
                    test::metal::write_texels(normal, std::vector(extent.pixels(), Texel::of(0, 0, 1)));
                    const denoising_request request{.image = image, .output = target, .albedo = albedo, .normal = normal, .quality = quality, .guides = denoising_guides_clean};
                    return measure(state, [&] { return call<denoising_filter_execute>(filter.get(), &request); }).transform([&] { return target; });
                })
                .transform([&](id<MTLTexture> _Nonnull cleaned) {
                    const auto texels = test::metal::texels<Texel>(cleaned);
                    const auto error = [](double sum, const Texel& texel) static {
                        const auto strayed = static_cast<double>(float{texel.lanes[1]} - level);
                        return sum + strayed * strayed;
                    };
                    return std::ranges::fold_left(texels, 0.0, error) / static_cast<double>(texels.size());
                });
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
            ->ArgsProduct({{extent.width}, {extent.height}, {0, 1}})
            ->UseRealTime()
            ->Unit(benchmark::kMillisecond);
    };
    add("denoising/view", denoising_quality_fast, {.width = 1920U, .height = 1080U});
    add("denoising/still", denoising_quality_high, {.width = 7680U, .height = 4320U});
}

}
