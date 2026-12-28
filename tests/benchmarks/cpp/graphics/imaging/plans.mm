#include "plans.hpp"

#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/counter.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "bench/results.hpp"
#include "bench/runner.hpp"
#include "graphics/scheduling/operations.hpp"
#include "graphics/scheduling/queue.hpp"
#include "metal/compute.hpp"
#include "metal/runner.hpp"
#include "surfaces.hpp"

namespace bench::imaging {

namespace {

using graphics::scheduling::Bound;
using graphics::scheduling::Executor;
using graphics::scheduling::Failure;
using graphics::scheduling::Operation;
using graphics::scheduling::Queue;

// --- [FIXTURES] ------------------------------------------------------------------------

auto picture_of(id<MTLDevice> _Nonnull device, Extent extent) -> id<MTLTexture> {
    MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:extent.width height:extent.height mipmapped:NO];
    descriptor.storageMode = MTLStorageModeShared;
    descriptor.usage = sampled_usage;
    return [device newTextureWithDescriptor:descriptor];
}

auto picture_of(id<MTLDevice> _Nonnull device, Extent extent, const Given& given) -> id<MTLTexture> {
    const id<MTLTexture> picture = picture_of(device, extent);
    const auto texels = std::views::indices(extent.pixels())
                        | std::views::transform([&](std::size_t at) { return given.texel(static_cast<std::uint32_t>(at % extent.width), static_cast<std::uint32_t>(at / extent.width)); })
                        | std::ranges::to<std::vector>();
    [picture replaceRegion:MTLRegionMake2D(0U, 0U, extent.width, extent.height) mipmapLevel:0U withBytes:texels.data() bytesPerRow:extent.width * sizeof(Texel)];
    return picture;
}

auto texels_in(id<MTLTexture> picture, Extent extent) -> std::vector<Texel> {
    std::vector<Texel> texels(extent.pixels());
    [picture getBytes:texels.data() bytesPerRow:extent.width * sizeof(Texel) fromRegion:MTLRegionMake2D(0U, 0U, extent.width, extent.height) mipmapLevel:0U];
    return texels;
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto opened(id<MTLDevice> _Nonnull device) -> std::expected<std::shared_ptr<Queue>, Failure> {
    const auto path = test::metal::companion_library().string();
    const scheduling_shaders shaders{.path = path.c_str(), .bytes = nullptr, .size = 0U};
    return Queue::open([device newMTL4CommandQueue], { .shaders = std::span{&shaders, 1U} });
}

auto planned(benchmark::State& state, const std::function<Work(const benchmark::State&)>& stated) -> void {
    @autoreleasepool {
        const auto work = std::invoke(stated, std::as_const(state));
        const Extent extent = extent_of(state);
        const auto measured = test::metal::default_device().transform_error(described).and_then([&](id<MTLDevice> device) {
            return opened(device).transform_error(&Failure::message).and_then([&](const std::shared_ptr<Queue>& queue) {
                const Executor executor{queue};
                const auto result = picture_of(device, extent);
                std::vector<Bound> bound(std::ranges::fold_left(work.given, work.picture, [](std::uint32_t most, const Given& given) static { return std::max(most, given.role); }) + 1U);
                std::ranges::for_each(work.given, [&](const Given& given) { bound[given.role].resource = picture_of(device, extent, given); });
                bound[work.picture].resource = result;
                const Operation operation{
                    .planner = work.planner,
                    .record = work.record.get(),
                    .request =
                        {.width = extent.width,
                            .height = extent.height,
                            .held = std::ranges::fold_left(work.given, std::uint64_t{}, [](std::uint64_t bits, const Given& given) static { return bits | (1ULL << given.role); }),
                            .wanted = 1ULL << work.picture},
                    .resources = bound
                };
                auto submit = [&] {
                    const double before = queue->usage().seconds;
                    return executor.run(std::span{&operation, 1U}).transform_error(&Failure::message).transform([&, before] { return queue->usage().seconds - before; });
                };
                return settle(submit).and_then([&](double) { return measure_gpu(state, 1, submit); }).transform([&] {
                    state.counters["gpu_peak_bytes"] = benchmark::Counter{static_cast<double>(queue->usage().peak)};
                    return work.holds(texels_in(result, extent));
                });
            });
        });
        record_digest(state, digest(std::array{state.range(0), state.range(1), std::int64_t{work.picture}}));
        verify(state, measured.value_or(false), measured.error_or("The operation made another picture than its record states"));
    }
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_plan(const std::string& name, std::function<Work(const benchmark::State&)> stated) -> benchmark::Benchmark& { return *benchmark::RegisterBenchmark(name, planned, std::move(stated)); }

}
