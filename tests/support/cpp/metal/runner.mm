#include "runner.hpp"

#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/counter.h>
#include <benchmark/state.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <numeric>
#include <optional>
#include <ranges>
#include <ratio>
#include <span>
#include <string>
#include <tuple>
#include <utility>
#include <variant>
#include <vector>

#include "bench/metric.hpp"
#include "bench/results.hpp"
#include "bench/runner.hpp"
#include "buffer.hpp"
#include "data/outcomes/overloaded.hpp"
#include "data/outcomes/traversal.hpp"
#include "graphics/scheduling/queue.h"
#include "graphics/session/session.h"

namespace bench {

namespace {

using data::outcomes::Overloaded;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto settled(const std::function<std::expected<double, std::string>()>& submit) -> std::expected<void, std::string> {
    constexpr auto window = 8UZ;
    constexpr auto most_windows = 64UZ;
    constexpr auto agreement = 0.05;
    const auto typical = [&] {
        return data::outcomes::traverse(std::views::indices(window), [&](std::size_t) { return submit(); }).transform([](std::vector<double> times) static {
            const auto middle = times.begin() + static_cast<std::ptrdiff_t>(times.size() / 2U);
            std::ranges::nth_element(times, middle);
            return std::midpoint(*std::ranges::max_element(times.begin(), middle), *middle);
        });
    };
    const auto from = [&typical](this const auto& self, std::optional<double> before, std::size_t left) -> std::expected<void, std::string> {
        return left == 0U ? std::expected<void, std::string>{std::unexpect, "GPU time never settled"}
                          : typical().and_then([&](double now) { return before && std::abs(now - *before) <= agreement * *before ? std::expected<void, std::string>{} : self(now, left - 1U); });
    };
    return from(std::nullopt, most_windows);
}

auto resource_of(id<MTLDevice> device, Extent extent, const Given& given) -> id<MTLResource> _Nullable {
    return given.content.visit(Overloaded{
        [&](const std::function<Texel(std::uint32_t, std::uint32_t)>& texel) -> id<MTLResource> { return picture_of(device, extent, texel); },
        [&](const std::vector<std::uint32_t>& words) -> id<MTLResource> {
            return [device newBufferWithBytes:words.data() length:words.size() * sizeof(std::uint32_t) options:MTLResourceStorageModeShared];
        }
    });
}

auto room_for(id<MTLDevice> device, Extent extent, const Work& work) -> id<MTLResource> _Nullable {
    return work.expected.visit(Overloaded{
        [&](const std::function<bool(std::span<const Texel>)>&) -> id<MTLResource> { return picture_of(device, extent); },
        [&](const std::vector<std::uint32_t>& words) -> id<MTLResource> {
            const auto most = std::ranges::fold_left(work.given, words.size(), [](std::size_t held, const Given& given) static {
                const auto* const items = std::get_if<std::vector<std::uint32_t>>(&given.content);
                return std::max(held, items != nullptr ? items->size() : 0UZ);
            });
            return [device newBufferWithLength:most * sizeof(std::uint32_t) options:MTLResourceStorageModeShared];
        }
    });
}

auto holds(const Work& work, id<MTLResource> made) -> bool {
    return work.expected.visit(Overloaded{
        [&](const std::function<bool(std::span<const Texel>)>& accepts) { return accepts(texels_of(static_cast<id<MTLTexture>>(made))); },
        [&](const std::vector<std::uint32_t>& words) { return std::ranges::equal(test::metal::buffer_span<const std::uint32_t>(static_cast<id<MTLBuffer>>(made)).first(words.size()), words); }
    });
}

}

auto record_gpu_context() -> void {
    describe("gpu", {{"gpu_peak_bytes", {.budget = Budget::ceiling, .unit = Unit::bytes}}});
    benchmark::AddCustomContext("gpu", MTLCreateSystemDefaultDevice().name.UTF8String);
}

// --- [PICTURES]

auto extent_of(const benchmark::State& state) -> Extent { return {.width = static_cast<std::uint32_t>(state.range(0)), .height = static_cast<std::uint32_t>(state.range(1))}; }

auto picture_of(id<MTLDevice> device, Extent extent) -> id<MTLTexture> _Nullable {
    MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:extent.width height:extent.height mipmapped:NO];
    descriptor.storageMode = MTLStorageModeShared;
    descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
    return [device newTextureWithDescriptor:descriptor];
}

auto picture_of(id<MTLDevice> device, Extent extent, const std::function<Texel(std::uint32_t, std::uint32_t)>& texel) -> id<MTLTexture> _Nullable {
    const id<MTLTexture> picture = picture_of(device, extent);
    const auto texels = std::views::indices(extent.pixels())
                        | std::views::transform([&](std::size_t at) { return texel(static_cast<std::uint32_t>(at % extent.width), static_cast<std::uint32_t>(at / extent.width)); })
                        | std::ranges::to<std::vector>();
    [picture replaceRegion:MTLRegionMake2D(0U, 0U, extent.width, extent.height) mipmapLevel:0U withBytes:texels.data() bytesPerRow:extent.width * sizeof(Texel)];
    return picture;
}

auto texels_of(id<MTLTexture> picture) -> std::vector<Texel> {
    std::vector<Texel> texels(picture.width * picture.height);
    [picture getBytes:texels.data() bytesPerRow:picture.width * sizeof(Texel) fromRegion:MTLRegionMake2D(0U, 0U, picture.width, picture.height) mipmapLevel:0U];
    return texels;
}

// --- [MEASUREMENT]

auto measure_gpu(benchmark::State& state, const std::function<std::expected<double, std::string>()>& submit) -> std::expected<void, std::string> {
    const auto timed = [&submit] {
        return submit().and_then([](double seconds) static {
            return std::isfinite(seconds) && seconds > 0.0 ? std::expected<double, std::string>{seconds} : std::expected<double, std::string>{std::unexpect, "The GPU reported no time"};
        });
    };
    std::chrono::duration<double, std::nano> wall{};
    return settled(timed)
        .and_then([&] {
            return measure(state, [&] {
                const auto started = std::chrono::steady_clock::now();
                const auto submitted = timed();
                wall += std::chrono::steady_clock::now() - started;
                return submitted.transform([&](double seconds) { state.SetIterationTime(seconds); }).transform_error([&](const std::string& failure) {
                    state.SkipWithError(failure);
                    return failure;
                });
            });
        })
        .transform([&] { state.counters["wall_ns"] = benchmark::Counter{wall.count(), benchmark::Counter::kAvgIterations}; });
}

auto run_plan(benchmark::State& state, Extent extent, const Work& work) -> void {
    @autoreleasepool {
        const id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        std::unique_ptr<graphics_session, std::constant_wrapper<graphics_session_close>> session{};
        const auto measured = call<graphics_session_open>([device newMTL4CommandQueue], nullptr, std::out_ptr(session)).and_then([&] {
            const auto held = work.given | std::views::transform([&](const Given& given) { return resource_of(device, extent, given); }) | std::ranges::to<std::vector>();
            const id<MTLResource> made = room_for(device, extent, work);
            std::vector<graphics_resource> resources(std::ranges::fold_left(work.given | std::views::transform(&Given::role), work.wanted, std::ranges::max) + 1UZ);
            std::ranges::for_each(std::views::zip(work.given, held), [&](const auto& row) { resources[std::get<0>(row).role].object = std::get<1>(row); });
            resources[work.wanted].object = made;
            const auto bits = std::ranges::fold_left(work.given, std::uint64_t{}, [](std::uint64_t among, const Given& given) static { return among | (1ULL << given.role); });
            const graphics_operation operation{
                .planner =
                    [](const void* plan, const scheduling_request* request, void* storage, std::size_t room, scheduling_refusal* refusal) static {
                        return static_cast<const Plan*>(plan)->states(request, storage, room, refusal);
                    },
                .record = &work.plan,
                .request = {.width = extent.width, .height = extent.height, .held = bits, .wanted = 1ULL << work.wanted},
                .resources = resources.data(),
                .resource_count = resources.size()
            };
            const auto submit = [&] {
                const auto before = graphics_session_usage_read(session.get()).seconds;
                return call<graphics_session_run>(session.get(), &operation, 1UZ, nullptr).transform([&] { return graphics_session_usage_read(session.get()).seconds - before; });
            };
            return measure_gpu(state, submit).transform([&] {
                state.counters["gpu_peak_bytes"] = benchmark::Counter{static_cast<double>(graphics_session_usage_read(session.get()).peak)};
                return holds(work, made);
            });
        });
        verify(state, measured.value_or(false), measured.error_or("The operation made another result than its record states"));
    }
}

}
