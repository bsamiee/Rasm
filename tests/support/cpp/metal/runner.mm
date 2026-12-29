#include "runner.hxx"

#include <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#include <IOKit/IOKitLib.h>
#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/counter.h>
#include <benchmark/state.h>
#include <benchmark/types.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <filesystem>
#include <format>
#include <functional>
#include <map>
#include <memory>
#include <numeric>
#include <optional>
#include <ranges>
#include <ratio>
#include <span>
#include <string>
#include <system_error>
#include <tuple>
#include <utility>
#include <variant>
#include <vector>

#include "bench/metric.hxx"
#include "bench/results.hxx"
#include "bench/runner.hxx"
#include "buffer.hxx"
#include "compute.hxx"
#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/traversal.hxx"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/queue.h"
#include "graphics/scheduling/queue.hxx"
#include "graphics/session/session.h"

namespace bench {

namespace {

using data::outcomes::each;
using data::outcomes::One_of;
using data::outcomes::Overloaded;
using graphics::scheduling::Bound;
using graphics::scheduling::Built;
using graphics::scheduling::Command;
using graphics::scheduling::Copy;
using graphics::scheduling::Draw;
using graphics::scheduling::Drawing;
using graphics::scheduling::Failure;
using graphics::scheduling::Fill;
using graphics::scheduling::Framework;
using graphics::scheduling::Group_memory;
using graphics::scheduling::Mapping;
using graphics::scheduling::Pass;
using graphics::scheduling::Queue;
using graphics::scheduling::Schedule;
using graphics::scheduling::Step;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto window = 8UZ;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto median(std::vector<double> times) -> double {
    const auto middle = times.begin() + static_cast<std::ptrdiff_t>(times.size() / 2U);
    std::ranges::nth_element(times, middle);
    return std::midpoint(*std::ranges::max_element(times.begin(), middle), *middle);
}

auto settled(const std::function<std::expected<double, std::string>()>& submit) -> std::expected<void, std::string> {
    constexpr auto most_windows = 64UZ;
    constexpr auto agreement = 0.05;
    const auto typical = [&] { return data::outcomes::traverse(std::views::indices(window), [&](std::size_t) { return submit(); }).transform(median); };
    const auto from = [&typical](this const auto& self, std::optional<double> before, std::size_t left) -> std::expected<void, std::string> {
        return left == 0U ? std::expected<void, std::string>{std::unexpect, "GPU time never settled"}
                          : typical().and_then([&](double now) { return before && std::abs(now - *before) <= agreement * *before ? std::expected<void, std::string>{} : self(now, left - 1U); });
    };
    return from(std::nullopt, most_windows);
}

// --- [RESOURCES]

auto resource_of(id<MTLDevice> device, Extent extent, const Given& given) -> id<MTLResource> _Nullable {
    return given.content.visit(Overloaded{
        [&](const std::function<Texel(std::uint32_t, std::uint32_t)>& texel) -> id<MTLResource> { return picture_of(device, given.size.value_or(extent), texel); },
        [&](const std::vector<std::uint32_t>& words) -> id<MTLResource> {
            return [device newBufferWithBytes:words.data() length:words.size() * sizeof(std::uint32_t) options:MTLResourceStorageModeShared];
        }
    });
}

auto room_for(id<MTLDevice> device, Extent extent, const Work& work) -> id<MTLResource> _Nullable {
    return work.expected.visit(Overloaded{
        [&](const std::function<bool(std::span<const Texel>)>&) -> id<MTLResource> { return picture_of(device, work.size.value_or(extent)); },
        [&](const std::vector<std::uint32_t>& words) -> id<MTLResource> {
            const auto most = std::ranges::fold_left(work.given, words.size(), [](std::size_t held, const Given& given) static {
                return given.content.visit(Overloaded{
                    [held](const std::vector<std::uint32_t>& items) { return std::max(held, items.size()); }, [held](const std::function<Texel(std::uint32_t, std::uint32_t)>&) { return held; }
                });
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

// --- [PASSES]

auto passes_of(const Step& step) -> std::vector<Pass> {
    return step.visit<std::vector<Pass>>(Overloaded{
        [](const Pass& pass) static { return std::vector{pass}; },
        [](const Drawing& drawing) static { return drawing.draws | std::views::transform(&Draw::pass) | std::ranges::to<std::vector>(); },
        [](const One_of<Fill, Copy, Command, Framework, Mapping> auto&) static { return std::vector<Pass>{}; }
    });
}

auto record_pipelines(benchmark::State& state, const Queue& queue, std::span<const Pass> passes) -> void {
    const auto built = [&](const Pass& pass) {
        auto limits = queue.built(pass.kernel).value_or(Built{});
        limits.group_bytes = std::ranges::fold_left(pass.memory | std::views::transform(&Group_memory::bytes), limits.group_bytes, std::plus{});
        return limits;
    };
    const auto all = passes | std::views::transform(built) | std::ranges::to<std::vector>();
    const auto most = [&](std::size_t Built::* field) { return static_cast<double>(std::ranges::fold_left(all | std::views::transform(field), 0UZ, std::ranges::max)); };
    const auto threads = std::ranges::fold_left_first(all | std::views::transform(&Built::group_threads) | std::views::filter([](std::size_t limit) static { return limit != 0UZ; }), std::ranges::min);
    state.counters["threads_per_threadgroup"] = benchmark::Counter{static_cast<double>(threads.value_or(0UZ))};
    state.counters["threadgroup_bytes"] = benchmark::Counter{most(&Built::group_bytes)};
    state.counters["render_imageblock_sample_bytes"] = benchmark::Counter{most(&Built::sample_bytes)};
}

auto record_passes(benchmark::State& state, const Queue& queue, std::span<const Step> steps) -> std::expected<void, Failure> {
    std::map<std::string, std::vector<double>> rounds;
    const auto timed = [&](std::size_t round) {
        return each(steps, [&](const Step& step) {
            const auto before = queue.usage().seconds;
            return queue.submit([&](Schedule& schedule) { return schedule.run(step); }).transform([&] {
                const auto passes = passes_of(step);
                auto& times = rounds[passes.empty() ? "transfer" : passes.front().kernel.name];
                times.resize(window);
                times[round] += queue.usage().seconds - before;
            });
        });
    };
    return each(std::views::indices(window), timed).transform([&] {
        std::ranges::for_each(rounds, [&](const auto& row) { state.counters[std::format("pass_{}_ns", row.first)] = benchmark::Counter{1.0e9 * median(row.second)}; });
    });
}

auto inspected(benchmark::State& state, id<MTL4CommandQueue> commands, const graphics_operation& stated, const std::filesystem::path& temporary) -> std::expected<void, std::string> {
    const auto folder = temporary / graphics::scheduling::text(NSUUID.UUID.UUIDString);
    const scheduling_shaders shaders{.path = GRAPHICS_SHADERS, .bytes = nullptr, .size = 0U};
    auto bound = std::views::counted(stated.resources, static_cast<std::ptrdiff_t>(stated.resource_count))
                 | std::views::transform([](const graphics_resource& given) static { return Bound{.resource = given.object}; })
                 | std::ranges::to<std::vector>();
    graphics::scheduling::Stream stream{};
    const graphics::scheduling::Operation operation{
        .planner = stated.planner, .record = stated.record, .request = stated.request, .resources = bound, .stream = stated.stream != nullptr ? &stream : nullptr
    };
    const auto recorded = Queue::open(commands, {.shaders = std::span{&shaders, 1UZ}, .archives = folder}).and_then([&](const std::shared_ptr<Queue>& queue) {
        return queue->steps(std::span{&operation, 1UZ}).and_then([&](const graphics::scheduling::Recording& recording) {
            const auto passes = recording.steps | std::views::transform(passes_of) | std::views::join | std::ranges::to<std::vector>();
            const auto kernels = passes | std::views::transform(&Pass::kernel) | std::ranges::to<std::vector>();
            return queue->prepare(std::span{kernels}).and_then([&] { return record_passes(state, *queue, recording.steps); }).transform([&] { record_pipelines(state, *queue, passes); });
        });
    });
    std::error_code absent{};
    const auto archived = std::ranges::fold_left(std::filesystem::directory_iterator{folder, absent}, std::uintmax_t{}, [](std::uintmax_t held, const std::filesystem::directory_entry& file) static {
        return std::max(held, file.file_size());
    });
    state.counters["pipeline_archive_bytes"] = benchmark::Counter{static_cast<double>(archived)};
    std::filesystem::remove_all(folder, absent);
    return recorded.transform_error([](Failure failure) static { return std::move(failure.message); });
}

// --- [DEVICES]

auto named(id<MTLDevice> device) -> std::string {
    const auto service = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(device.registryID));
    NSNumber* const cores = CFBridgingRelease(IORegistryEntryCreateCFProperty(service, CFSTR("gpu-core-count"), kCFAllocatorDefault, 0U));
    IOObjectRelease(service);
    return std::format("{} {}-core", device.name.UTF8String, cores.intValue);
}

}

auto record_gpu_context() -> void {
    describe("gpu",
        {{"gpu_peak_bytes", {.budget = Budget::ceiling, .unit = Unit::bytes}},
            {"gpu_allocated_bytes", {.budget = Budget::zero_tolerance, .sampling = Sampling::exact, .unit = Unit::bytes}},
            {"threads_per_threadgroup", {.budget = Budget::ceiling, .polarity = Polarity::higher, .sampling = Sampling::exact}},
            {"threadgroup_bytes", {.budget = Budget::ceiling, .sampling = Sampling::exact, .unit = Unit::bytes}},
            {"render_imageblock_sample_bytes", {.budget = Budget::ceiling, .sampling = Sampling::exact, .unit = Unit::bytes}},
            {"pipeline_archive_bytes", {.budget = Budget::ceiling, .sampling = Sampling::exact, .unit = Unit::bytes}},
            {"pass_*_ns", {.sampling = Sampling::context, .unit = Unit::nanoseconds}}});
    benchmark::AddCustomContext("gpu", named(MTLCreateSystemDefaultDevice()));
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
    write_texels(picture, texel);
    return picture;
}

auto write_texels(id<MTLTexture> _Nullable target, const std::function<Texel(std::uint32_t, std::uint32_t)>& texel) -> void {
    const auto region = MTLRegionMake2D(0U, 0U, target.width, target.height);
    const auto texels = std::views::indices(region.size.width * region.size.height)
                        | std::views::transform([&texel, width = region.size.width](std::size_t at) { return texel(static_cast<std::uint32_t>(at % width), static_cast<std::uint32_t>(at / width)); })
                        | std::ranges::to<std::vector>();
    [target replaceRegion:region mipmapLevel:0U withBytes:texels.data() bytesPerRow:region.size.width * sizeof(Texel)];
}

auto texels_of(id<MTLTexture> picture) -> std::vector<Texel> {
    const auto region = MTLRegionMake2D(0U, 0U, picture.width, picture.height);
    std::vector<Texel> texels(region.size.width * region.size.height);
    [picture getBytes:texels.data() bytesPerRow:region.size.width * sizeof(Texel) fromRegion:region mipmapLevel:0U];
    return texels;
}

// --- [MEASUREMENT]

auto measure_gpu(benchmark::State& state, const std::function<std::expected<double, std::string>()>& submit, benchmark::IterationCount batch, std::chrono::steady_clock::time_point (&now)() noexcept)
    -> std::expected<void, std::string> {
    const id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    const auto timed = [&submit] {
        return submit().and_then([](double seconds) static {
            return std::isfinite(seconds) && seconds > 0.0 ? std::expected<double, std::string>{seconds} : std::expected<double, std::string>{std::unexpect, "The GPU reported no time"};
        });
    };
    std::chrono::duration<double, std::nano> wall{};
    NSUInteger allocated{};
    return settled(timed)
        .and_then([&] {
            allocated = device.currentAllocatedSize;
            return measure_batch(state, batch, [&] {
                const auto started = now();
                const auto submitted = timed();
                wall += now() - started;
                return submitted.transform([&](double seconds) { state.SetIterationTime(seconds); }).transform_error([&](const std::string& failure) {
                    state.SkipWithError(failure);
                    return failure;
                });
            });
        })
        .transform([&] {
            state.counters["wall_ns"] = benchmark::Counter{wall.count(), benchmark::Counter::kAvgIterations};
            state.counters["gpu_allocated_bytes"] = benchmark::Counter{static_cast<double>(std::saturating_sub(device.currentAllocatedSize, allocated))};
        });
}

auto run_plan(benchmark::State& state, Extent extent, const Work& work, std::filesystem::path (&temporary)()) -> void {
    @autoreleasepool {
        constexpr auto timed_ticks = 1000.0;
        constexpr auto most_repeats = 256.0;
        const id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        const id<MTL4CommandQueue> commands = [device newMTL4CommandQueue];
        const auto& folder = Measurement::capture_directory();
        NS_VALID_UNTIL_END_OF_SCOPE NSString* const script = test::metal::pipeline_script(folder ? test::metal::ns_string(folder->native()) : nil);
        const scheduling_opening opening{.script = script.fileSystemRepresentation, .kept = work.renewed ? 1U : 0U};
        std::unique_ptr<graphics_session, std::constant_wrapper<graphics_session_destroy>> session{};
        const auto opened =
            commands != nil ? call<graphics_session_open>(commands, &opening, std::out_ptr(session)) : std::expected<void, std::string>{std::unexpect, "Cannot create a Metal command queue"};
        const auto measured = opened.and_then([&] {
            const std::unique_ptr<graphics_stream, std::constant_wrapper<graphics_stream_destroy>> stream{work.followed ? graphics_stream_create() : nullptr};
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
                .resource_count = resources.size(),
                .stream = stream.get()
            };
            const auto submit = [&](std::span<const graphics_operation> operations) {
                const auto before = graphics_session_usage_read(session.get()).seconds;
                return call<graphics_session_run>(session.get(), operations.data(), operations.size(), nullptr).transform([&] { return graphics_session_usage_read(session.get()).seconds - before; });
            };
            const std::span once{&operation, 1UZ};
            return submit(once)
                .and_then([&](double) { return submit(once); })
                .and_then([&](double seconds) {
                    const auto least = timed_ticks / static_cast<double>([device queryTimestampFrequency]);
                    const std::vector operations(static_cast<std::size_t>(std::clamp(std::ceil(least / seconds), 1.0, most_repeats)), operation);
                    return measure_gpu(state, [&] { return submit(operations); }, static_cast<benchmark::IterationCount>(operations.size()));
                })
                .transform([&] {
                    state.counters["gpu_peak_bytes"] = benchmark::Counter{static_cast<double>(graphics_session_usage_read(session.get()).peak)};
                    return holds(work, made);
                })
                .and_then([&](bool right) { return inspected(state, commands, operation, temporary()).transform([right] { return right; }); });
        });
        verify(state, measured.value_or(false), measured.error_or("The operation made another result than its record states"));
    }
}

}
