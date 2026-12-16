#include "metal/runner.hpp"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/counter.h>
#include <benchmark/state.h>
#include <benchmark/types.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cctype>
#include <chrono>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <filesystem>
#include <format>
#include <functional>
#include <map>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <variant>
#include <vector>

#include "bench/metric.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "metal/buffer.hpp"
#include "metal/compute.hpp"
#include "metal/pipeline_metrics.hpp"

namespace bench {

namespace {

using test::metal::Commit_mode;
using test::metal::Commit_timing;
using test::metal::Compute_harness;
using test::metal::Overloaded;
using test::metal::Pass_timing;
using test::metal::Pipeline_metrics;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr double timed_ticks = 1000.0;

constexpr std::array gpu_metrics{
    Metric{.name = "*_ns", .unit = Unit::nanoseconds},
    Metric{.name = "gpu_allocated_bytes", .budget = Budget::zero_tolerance, .sampling = Sampling::exact, .unit = Unit::bytes},
    Metric{.name = "gpu_passes", .budget = Budget::ceiling, .sampling = Sampling::exact},
    Metric{.name = "gpu_bytes", .budget = Budget::ceiling, .sampling = Sampling::exact, .unit = Unit::bytes},
    Metric{.name = "pipeline_binary_bytes", .budget = Budget::ceiling, .sampling = Sampling::exact, .unit = Unit::bytes},
    Metric{.name = "threadgroup_bytes", .budget = Budget::ceiling, .sampling = Sampling::exact, .unit = Unit::bytes},
    Metric{.name = "tile_bytes", .budget = Budget::ceiling, .sampling = Sampling::exact, .unit = Unit::bytes},
    Metric{.name = "resource_bytes", .sampling = Sampling::context, .unit = Unit::bytes},
    Metric{.name = "residency_bytes", .sampling = Sampling::context, .unit = Unit::bytes},
    Metric{.name = "residency_allocations", .sampling = Sampling::context},
    Metric{.name = "max_threads_per_threadgroup", .polarity = Polarity::higher, .sampling = Sampling::context},
    Metric{.name = "simd_width", .polarity = Polarity::higher, .sampling = Sampling::context},
    Metric{.name = "occupancy_ratio", .polarity = Polarity::higher, .sampling = Sampling::context},
    Metric{.name = "mpix_per_sec", .polarity = Polarity::higher, .sampling = Sampling::context, .unit = Unit::megapixels_per_second}
};

// --- [MODELS] --------------------------------------------------------------------------

struct Context_entry {
    std::string key;
    std::string value;
};

struct Metric_writer {
    std::size_t amount;
    void (*record)(benchmark::State&, std::size_t);
};

struct Pixel_layout {
    MTLPixelFormat format;
    std::size_t stride;
    bool (*finite)(std::span<const std::byte>) noexcept;
};

// --- [SERVICES] ------------------------------------------------------------------------

struct Gpu_session {
    struct Submission {
        test::metal::Gpu_commit commit;
        std::size_t frames;
        std::size_t last;
    };

    struct Totals {
        double encode_ns{};
        double cpu_wait_ns{};
        double gpu_stall_ns{};
        std::size_t frames{};
        std::size_t submissions{};
        std::map<std::string, double, std::less<>> spans{};
    };

    auto schedule(std::size_t repeats) -> void {
        repeats_ = repeats;
        batches_ = std::views::indices(frames_.size()) | std::views::transform([this](std::size_t start) {
            return std::views::iota(start, start + repeats_)
                   | std::views::transform([this](std::size_t at) -> const auto& { return frames_[at % frames_.size()]; })
                   | std::views::join
                   | std::ranges::to<std::vector>();
        }) | std::ranges::to<std::vector>();
    }

    auto step() -> std::expected<double, std::string> {
        const auto submit = [this] {
            const std::size_t start = next_;
            next_ = (start + repeats_) % frames_.size();
            return harness_.commit(batches_[start], residency_, workload_.mode, clock_).transform_error(described).transform([&](test::metal::Gpu_commit made) {
                return Submission{.commit = std::move(made), .frames = repeats_, .last = (start + repeats_ - 1U) % frames_.size()};
            });
        };
        const auto primed = pending_ ? std::expected<void, std::string>{} : submit().transform([this](Submission made) { pending_.emplace(std::move(made)); });
        return primed.and_then(submit).and_then([this](Submission fresh) {
            const auto finished = pending_->commit.wait().transform_error(described);
            const std::size_t frame_count = pending_->frames;
            pending_.emplace(std::move(fresh));
            return finished.and_then([this, frame_count](const Commit_timing& timing) -> std::expected<double, std::string> {
                const bool ordered = timing.gpu.start >= previous_end_;
                const double stall_ns = previous_end_ > 0.0 && ordered ? (timing.gpu.start - previous_end_) * 1.0e9 : 0.0;
                previous_end_ = timing.gpu.end;
                std::ranges::for_each(recorded_, [&](Totals& totals) {
                    totals.encode_ns += timing.encode_ns;
                    totals.cpu_wait_ns += timing.cpu_wait_ns;
                    totals.gpu_stall_ns += stall_ns;
                    totals.frames += frame_count;
                    totals.submissions += 1U;
                    std::ranges::for_each(timing.spans, [&totals](const Pass_timing& item) {
                        const auto label = item.label | std::views::transform([](char ch) {
                            return std::isalnum(static_cast<unsigned char>(ch)) != 0 ? static_cast<char>(std::tolower(static_cast<unsigned char>(ch))) : '_';
                        }) | std::ranges::to<std::string>();
                        totals.spans[label] += item.ns;
                    });
                });
                return ordered ? std::expected<double, std::string>{timing.gpu.seconds() / static_cast<double>(frame_count)}
                               : std::unexpected{std::string{"Metal 4 commits overlapped, so their GPU intervals stretch each other"}};
            });
        });
    }

    auto drain() -> std::expected<std::size_t, std::string> {
        const auto finished = pending_ ? pending_->commit.wait().transform_error(described).transform([last = pending_->last](const Commit_timing&) { return last; })
                                       : std::expected<std::size_t, std::string>{std::unexpect, "No GPU commit ran before the oracle"};
        pending_.reset();
        return finished;
    }

    auto record_counters(benchmark::State& state, const Totals& totals, NSUInteger gpu_allocated_bytes) const -> void {
        const auto frames_divisor = static_cast<double>(std::max<std::size_t>(1U, totals.frames));
        const auto submissions_divisor = static_cast<double>(std::max<std::size_t>(1U, totals.submissions));
        const auto res_metrics = residency_.metrics();
        state.counters["encode_ns"] = benchmark::Counter{totals.encode_ns / frames_divisor};
        state.counters["cpu_wait_ns"] = benchmark::Counter{totals.cpu_wait_ns / frames_divisor};
        state.counters["gpu_stall_ns"] = benchmark::Counter{totals.gpu_stall_ns / submissions_divisor};
        state.counters["gpu_allocated_bytes"] = benchmark::Counter{static_cast<double>(gpu_allocated_bytes)};
        state.counters["gpu_passes"] = benchmark::Counter{static_cast<double>(frames_.front().size())};
        state.counters["resource_bytes"] = benchmark::Counter{static_cast<double>(res_metrics.resource_bytes + pipeline_.allocated_bytes)};
        state.counters["residency_bytes"] = benchmark::Counter{static_cast<double>(res_metrics.residency_bytes)};
        state.counters["residency_allocations"] = benchmark::Counter{static_cast<double>(res_metrics.allocation_count)};
        state.counters["max_threads_per_threadgroup"] = benchmark::Counter{static_cast<double>(pipeline_.max_threads_per_threadgroup)};
        state.counters["simd_width"] = benchmark::Counter{static_cast<double>(pipeline_.simd_width)};
        state.counters["occupancy_ratio"] = benchmark::Counter{pipeline_.occupancy_ratio};
        state.counters["threadgroup_bytes"] = benchmark::Counter{static_cast<double>(pipeline_.threadgroup_bytes)};
        state.counters["tile_bytes"] = benchmark::Counter{static_cast<double>(pipeline_.tile_bytes)};
        state.counters["pipeline_binary_bytes"] = benchmark::Counter{static_cast<double>(pipeline_.binary_bytes)};
        std::ranges::for_each(totals.spans, [&, kind = workload_.mode == Commit_mode::pass_timestamps ? "pass" : "stage"](const auto& span) {
            state.counters[std::format("{}_{}_ns", kind, span.first)] = benchmark::Counter{span.second / frames_divisor};
        });
        record_throughput(state, workload_.pixels, workload_.bytes, workload_.complexity);
    }

    auto measure(benchmark::State& state, std::invocable<const Compute_harness&, const std::variant<id<MTLBuffer>, id<MTLTexture>>&> auto&& read_digest) -> void {
        const auto submit = [this] { return step(); };
        const NSUInteger frequency_hz = [harness_.device() queryTimestampFrequency];
        recorded_.reset();
        schedule(1U);
        const auto warmed = frequency_hz == 0U ? std::expected<double, std::string>{std::unexpect, "Metal did not report a GPU timestamp frequency"}
                                               : settle(submit).and_then([&, frequency = static_cast<double>(frequency_hz)](double seconds) -> std::expected<double, std::string> {
                                                     const auto ticks = frequency * seconds;
                                                     return ticks >= 0.5 && std::isfinite(ticks) ? [&] {
                                                         const auto minimum = static_cast<std::size_t>(std::ceil(timed_ticks / ticks));
                                                         const auto stride = frames_.size();
                                                         const auto repeats = 1U + (((minimum + stride - 2U) / stride) * stride);
                                                         schedule(repeats);
                                                         return repeats == 1U ? std::expected<double, std::string>{seconds} : settle(submit);
                                                     }()
                                                                                                 : std::expected<double, std::string>{std::unexpect, "GPU interval is shorter than one timestamp tick"};
                                                 });
        NSUInteger allocated_delta = 0U;
        const auto completed = warmed
                                   .transform_error([this](const std::string& failure) {
                                       const auto drained = pending_ ? drain() : std::expected<std::size_t, std::string>{0UZ};
                                       return drained.has_value() ? failure : std::format("{} (waiting for the pending GPU commit also failed with {})", failure, drained.error());
                                   })
                                   .and_then([&](double) {
                                       const NSUInteger allocated_before = harness_.device().currentAllocatedSize;
                                       recorded_.emplace();
                                       const auto measured = measure_gpu(state, submit, clock_);
                                       const auto drained = drain();
                                       const NSUInteger allocated_after = harness_.device().currentAllocatedSize;
                                       allocated_delta = allocated_after > allocated_before ? allocated_after - allocated_before : 0U;
                                       return measured.and_then([&] { return drained; });
                                   });
        completed ? verify_oracle(state, expected_[*completed], std::invoke(read_digest, harness_, workload_.output)) : verify_oracle(state, false, completed.error());
        const auto totals = state.skipped() ? std::nullopt : std::exchange(recorded_, std::nullopt);
        std::ranges::for_each(totals, [&](const Totals& recorded) { record_counters(state, recorded, allocated_delta); });
    }

    const test::metal::Compute_harness& harness_;
    const std::vector<std::vector<std::variant<test::metal::Kernel, test::metal::Fill, test::metal::Copy, test::metal::Compiled_render>>>& frames_;
    std::vector<std::uint64_t> expected_;
    const std::function<std::chrono::steady_clock::time_point()>& clock_;
    test::metal::Residency_scope residency_;
    test::metal::Pipeline_metrics pipeline_;
    const Gpu_workload& workload_;
    std::vector<std::vector<std::variant<test::metal::Kernel, test::metal::Fill, test::metal::Copy, test::metal::Compiled_render>>> batches_{};
    std::optional<Submission> pending_{};
    std::size_t repeats_{};
    std::size_t next_{};
    double previous_end_{};
    std::optional<Totals> recorded_{};
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename Scalar>
auto all_finite(std::span<const std::byte> bytes) noexcept -> bool {
    const std::size_t count = bytes.size() / sizeof(Scalar);
    return bytes.size() % sizeof(Scalar) == 0U && std::ranges::all_of(std::views::indices(count), [bytes](std::size_t at) {
        std::array<std::byte, sizeof(Scalar)> raw{};
        std::ranges::copy(bytes.subspan(at * sizeof(Scalar), sizeof(Scalar)), raw.begin());
        return std::isfinite(static_cast<float>(std::bit_cast<Scalar>(raw)));
    });
}

auto always_finite(std::span<const std::byte>) noexcept -> bool { return true; }

auto pixel_layout_of(MTLPixelFormat format) noexcept -> Pixel_layout {
    constexpr std::array layouts{
        Pixel_layout{.format = MTLPixelFormatRGBA32Float, .stride = 16U, .finite = all_finite<float>},
        Pixel_layout{.format = MTLPixelFormatRG32Float, .stride = 8U, .finite = all_finite<float>},
        Pixel_layout{.format = MTLPixelFormatR32Float, .stride = 4U, .finite = all_finite<float>},
        Pixel_layout{.format = MTLPixelFormatRGBA16Float, .stride = 8U, .finite = all_finite<_Float16>},
        Pixel_layout{.format = MTLPixelFormatRG16Float, .stride = 4U, .finite = all_finite<_Float16>},
        Pixel_layout{.format = MTLPixelFormatR16Float, .stride = 2U, .finite = all_finite<_Float16>},
        Pixel_layout{.format = MTLPixelFormatRGBA8Unorm, .stride = 4U, .finite = always_finite},
        Pixel_layout{.format = MTLPixelFormatBGRA8Unorm, .stride = 4U, .finite = always_finite},
        Pixel_layout{.format = MTLPixelFormatRG8Unorm, .stride = 2U, .finite = always_finite},
        Pixel_layout{.format = MTLPixelFormatR8Unorm, .stride = 1U, .finite = always_finite},
        Pixel_layout{.format = MTLPixelFormatRGBA32Uint, .stride = 16U, .finite = always_finite},
        Pixel_layout{.format = MTLPixelFormatR32Uint, .stride = 4U, .finite = always_finite}
    };
    const auto matched = std::ranges::find(layouts, format, &Pixel_layout::format);
    return matched != layouts.end() ? *matched : Pixel_layout{.format = format, .stride = 1U, .finite = always_finite};
}

auto varied_blocks(std::span<const std::byte> bytes, std::size_t stride) noexcept -> bool {
    const std::size_t count = stride == 0U ? 0U : bytes.size() / stride;
    const auto first = count > 0U ? bytes.first(stride) : std::span<const std::byte>{};
    return count <= 1U || std::ranges::any_of(std::views::iota(1UZ, count), [bytes, stride, first](std::size_t at) { return !std::ranges::equal(bytes.subspan(at * stride, stride), first); });
}

auto verified_digest(const Compute_harness& harness, const std::variant<id<MTLBuffer>, id<MTLTexture>>& output) -> std::expected<std::uint64_t, std::string> {
    const Overloaded digested{
        [&harness](id<MTLBuffer> buffer) -> std::expected<std::uint64_t, std::string> {
            const bool accessible = buffer != nil && buffer.device == harness.device() && buffer.storageMode == MTLStorageModeShared && buffer.contents != nullptr && buffer.length != 0;
            return accessible ? [&] -> std::expected<std::uint64_t, std::string> {
                const auto bytes = test::metal::buffer_span<const std::byte>(static_cast<id<MTLBuffer> _Nonnull>(buffer));
                return varied_blocks(bytes, 1U) ? std::expected<std::uint64_t, std::string>{digest(bytes)} : std::unexpected{std::string{"GPU output buffer is uniform across all bytes"}};
            }()
                              : std::expected<std::uint64_t, std::string>{std::unexpect, "Expected a shared GPU output buffer on the dispatch device"};
        },
        [&harness](id<MTLTexture> texture) -> std::expected<std::uint64_t, std::string> {
            return harness.read_texture<std::byte>(texture).transform_error(described).and_then([texture](const std::vector<std::byte>& bytes) -> std::expected<std::uint64_t, std::string> {
                const Pixel_layout layout = pixel_layout_of(texture.pixelFormat);
                return !layout.finite(bytes)                  ? std::expected<std::uint64_t, std::string>{std::unexpect, "GPU output texture contains non-finite values"}
                       : !varied_blocks(bytes, layout.stride) ? std::expected<std::uint64_t, std::string>{std::unexpect, "GPU output texture is uniform across all texels"}
                                                              : std::expected<std::uint64_t, std::string>{digest(bytes)};
            });
        }
    };
    return output.visit(digested);
}

auto registry_number(io_registry_entry_t entry, CFStringRef key) -> std::optional<long long> {
    const std::unique_ptr<const void, decltype([](CFTypeRef held) noexcept { CFRelease(held); })> value{IORegistryEntryCreateCFProperty(entry, key, kCFAllocatorDefault, 0)};
    long long number{};
    return value && CFGetTypeID(value.get()) == CFNumberGetTypeID() && CFNumberGetValue(static_cast<CFNumberRef>(value.get()), kCFNumberLongLongType, &number) != 0 ? std::optional{number}
                                                                                                                                                                    : std::nullopt;
}

}

auto open_context(const std::filesystem::path& metallib, std::function<std::chrono::steady_clock::time_point()> now_fn) -> std::expected<std::shared_ptr<Bench_context>, std::string> {
    return test::metal::Compute_harness::open(metallib).transform_error(described).transform([&now_fn](test::metal::Compute_harness harness) {
        auto inspector = test::metal::Pipeline_inspector::open(harness);
        return std::make_shared<Bench_context>(Bench_context{.harness = std::move(harness), .inspector = std::move(inspector), .clock = std::move(now_fn)});
    });
}

auto extent_of(const benchmark::State& state) -> Extent { return {.width = static_cast<std::uint32_t>(state.range(0)), .height = static_cast<std::uint32_t>(state.range(1))}; }

auto sized(benchmark::Benchmark& registered, std::span<const Extent> sizes, std::optional<Parameter> parameter) -> void {
    const auto values = parameter.transform([](Parameter axis) { return axis.values | std::ranges::to<std::vector>(); });
    std::ranges::for_each(sizes, [&](Extent extent) {
        const auto width = static_cast<std::int64_t>(extent.width);
        const auto height = static_cast<std::int64_t>(extent.height);
        values ? registered.ArgsProduct({{width}, {height}, *values}) : registered.ArgPair(width, height);
    });
    auto names = std::vector<std::string>{"width", "height"};
    std::ranges::for_each(parameter, [&](Parameter axis) { names.emplace_back(axis.name); });
    registered.ArgNames(names)->UseManualTime()->Unit(benchmark::kMicrosecond)->Complexity(benchmark::oN);
}

auto record_throughput(benchmark::State& state, std::size_t pixels, std::size_t bytes, std::size_t complexity) -> void {
    const std::array writers{
        Metric_writer{
            .amount = pixels,
            .record =
                +[](benchmark::State& measured, std::size_t count) {
                    measured.counters["mpix_per_sec"] = benchmark::Counter{static_cast<double>(measured.iterations()) * static_cast<double>(count) / 1.0e6, benchmark::Counter::kIsRate};
                }
        },
        Metric_writer{
            .amount = bytes,
            .record =
                +[](benchmark::State& measured, std::size_t count) {
                    measured.counters["gpu_bytes"] = benchmark::Counter{static_cast<double>(count)};
                    measured.SetBytesProcessed(measured.iterations() * static_cast<std::int64_t>(count));
                }
        },
        Metric_writer{.amount = complexity, .record = +[](benchmark::State& measured, std::size_t count) { measured.SetComplexityN(static_cast<benchmark::ComplexityN>(count)); }}
    };
    std::ranges::for_each(writers | std::views::filter([](Metric_writer row) { return row.amount > 0U; }), [&state](Metric_writer row) { row.record(state, row.amount); });
}

auto measure_frames(benchmark::State& state, Bench_context& context, const Gpu_workload& workload) -> std::expected<void, std::string> {
    const auto& harness = context.harness;
    const auto& output = workload.output;
    return test::metal::collected(workload.frames | std::views::transform([&](const auto& frame) { return harness.compile(frame); })).transform_error(described).and_then([&](const auto& compiled) {
        return harness.residency_scope(compiled).transform_error(described).and_then([&](test::metal::Residency_scope residency) {
            const auto reference = [&](const auto& frame) {
                return test::metal::collected(frame | std::views::transform([&](const auto& command) {
                    return harness.commit(std::span{&command, 1U}, residency).and_then([](const test::metal::Gpu_commit& made) { return made.wait(); });
                }))
                    .transform_error(described)
                    .and_then([&](const auto&) { return verified_digest(harness, output); });
            };
            return test::metal::collected(compiled | std::views::transform(reference)).and_then([&](std::vector<std::uint64_t> expected) {
                auto ordered = expected;
                std::ranges::sort(ordered);
                const bool distinct = expected.size() >= 2U && std::ranges::adjacent_find(ordered) == ordered.end();
                return test::metal::require(distinct, test::metal::Compute_failure::readback, "Alternating frames must produce distinct output digests").transform_error(described).transform([&] {
                    Gpu_session{harness, compiled, std::move(expected), context.clock, std::move(residency), context.inspector.inspect_graph(compiled.front()), workload}.measure(
                        state, verified_digest);
                });
            });
        });
    });
}

auto record_gpu_context() -> void {
    describe("gpu", gpu_metrics);
    const auto described_by = [](id<MTLDevice> _Nonnull gpu) {
        const io_service_t accelerator = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AGXAccelerator"));
        const auto cores = registry_number(accelerator, CFSTR("gpu-core-count"));
        IOObjectRelease(accelerator);
        const auto name = gpu.name.UTF8String;
        const auto architecture = gpu.architecture.name.UTF8String;
        const auto counter = [sets = gpu.counterSets](MTLCommonCounterSet target) {
            return std::ranges::any_of(std::views::indices(sets.count), [=](NSUInteger index) { return [sets[index].name isEqualToString:target]; });
        };
        const auto sampling = [gpu](MTLCounterSamplingPoint point) { return static_cast<bool>([gpu supportsCounterSampling:point]); };
        return std::vector<Context_entry>{
            {.key = "gpu",
                .value = name == nullptr ? std::string{}
                         : cores         ? std::format("{} {}-core", name, *cores)
                                         : std::string{name}},
            {.key = "gpu_arch", .value = architecture == nullptr ? std::string{} : std::string{architecture}},
            {.key = "gpu_max_working_set_bytes", .value = std::to_string(gpu.recommendedMaxWorkingSetSize)},
            {.key = "gpu_max_threadgroup_bytes", .value = std::to_string(gpu.maxThreadgroupMemoryLength)},
            {.key = "gpu_timestamp_hz", .value = std::to_string([gpu queryTimestampFrequency])},
            {.key = "gpu_counter_sets",
                .value = std::format("timestamp={:d},stage_utilization={:d},statistic={:d}",
                    counter(MTLCommonCounterSetTimestamp),
                    counter(MTLCommonCounterSetStageUtilization),
                    counter(MTLCommonCounterSetStatistic))},
            {.key = "gpu_counter_sampling",
                .value = std::format("stage={:d},draw={:d},dispatch={:d},tile={:d},blit={:d}",
                    sampling(MTLCounterSamplingPointAtStageBoundary),
                    sampling(MTLCounterSamplingPointAtDrawBoundary),
                    sampling(MTLCounterSamplingPointAtDispatchBoundary),
                    sampling(MTLCounterSamplingPointAtTileDispatchBoundary),
                    sampling(MTLCounterSamplingPointAtBlitBoundary))}
        };
    };
    std::ranges::for_each(test::metal::select_device().transform(described_by).value_or({}), [](const Context_entry& row) { benchmark::AddCustomContext(row.key, row.value); });
}

}
