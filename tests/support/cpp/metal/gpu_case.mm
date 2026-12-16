#include "metal/gpu_case.hpp"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/counter.h>

#include <algorithm>
#include <array>
#include <cctype>
#include <format>
#include <map>
#include <memory>
#include <string>
#include <string_view>
#include <utility>
#include <variant>
#include <vector>

#include "bench/metric.hpp"
#include "bench/oracle.hpp"
#include "metal/workload.hpp"

namespace rasm::bench {

namespace {

using test::metal::Commit_mode;
using test::metal::Commit_timing;
using test::metal::Compute_harness;
using test::metal::Copy;
using test::metal::Overloaded;
using test::metal::Pass_timing;
using test::metal::Pipeline_metrics;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr double timed_ticks = 1000.0;

constexpr std::array gpu_metrics{
    Metric{.name = "*_ns", .unit = Unit::nanoseconds},
    Metric{.name = "*_bytes", .budget = Budget::ceiling, .unit = Unit::bytes},
    Metric{.name = "pipeline_*_instructions", .budget = Budget::instructions},
    Metric{.name = "residency_allocations", .budget = Budget::ceiling},
    Metric{.name = "max_threads_per_threadgroup", .polarity = Polarity::higher, .sampling = Sampling::context},
    Metric{.name = "simd_width", .polarity = Polarity::higher, .sampling = Sampling::context},
    Metric{.name = "occupancy_ratio", .polarity = Polarity::higher, .sampling = Sampling::context},
    Metric{.name = "mpix_per_sec", .polarity = Polarity::higher, .unit = Unit::megapixels_per_second}
};

// --- [SERVICES] ------------------------------------------------------------------------

struct Gpu_case {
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

    auto schedule(std::size_t repeats) -> void;
    auto step() -> std::expected<double, std::string>;
    auto drain() -> std::expected<std::size_t, std::string>;
    auto record_counters(benchmark::State& state, const Totals& totals, NSUInteger gpu_allocated_bytes) const -> void;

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

    auto measure(benchmark::State& state) -> void;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto digest_of(const Compute_harness& harness, const std::variant<id<MTLBuffer>, id<MTLTexture>>& output) -> std::expected<std::uint64_t, std::string> {
    const Overloaded digested{
        [&harness](id<MTLBuffer> buffer) -> std::expected<std::uint64_t, std::string> {
            return buffer != nil && buffer.device == harness.device() && buffer.storageMode == MTLStorageModeShared && buffer.contents != nullptr && buffer.length != 0
                       ? std::expected<std::uint64_t, std::string>{digest(test::metal::buffer_span<const std::byte>(static_cast<id<MTLBuffer> _Nonnull>(buffer)))}
                       : std::expected<std::uint64_t, std::string>{std::unexpect, "Expected a shared GPU output buffer on the dispatch device"};
        },
        [&harness](id<MTLTexture> texture) { return harness.read_texture<std::byte>(texture).transform_error(described).transform([](const std::vector<std::byte>& bytes) { return digest(bytes); }); }
    };
    return output.visit(digested);
}

auto registry_number(io_registry_entry_t entry, CFStringRef key) -> std::optional<long long> {
    const std::unique_ptr<const void, decltype([](CFTypeRef held) noexcept { CFRelease(held); })> value{IORegistryEntryCreateCFProperty(entry, key, kCFAllocatorDefault, 0)};
    long long number{};
    return value && CFGetTypeID(value.get()) == CFNumberGetTypeID() && CFNumberGetValue(static_cast<CFNumberRef>(value.get()), kCFNumberLongLongType, &number) != 0 ? std::optional{number}
                                                                                                                                                                    : std::nullopt;
}

auto sanitized_metric_label(std::string_view raw) -> std::string {
    return raw
           | std::views::transform([](char ch) { return std::isalnum(static_cast<unsigned char>(ch)) != 0 ? static_cast<char>(std::tolower(static_cast<unsigned char>(ch))) : '_'; })
           | std::ranges::to<std::string>();
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto measure_frames(benchmark::State& state, Bench_context& context, const Gpu_workload& workload) -> std::expected<void, std::string> {
    const auto& harness = context.harness;
    const auto& output = workload.output;
    return test::metal::collected(workload.frames | std::views::transform([&](const auto& frame) { return harness.compile(frame); }))
        .transform_error(described)
        .and_then([&](const auto& compiled) {
            return harness.residency_scope(compiled, context.clock).transform_error(described).and_then([&](test::metal::Residency_scope residency) {
                const auto reference = [&](const auto& frame) {
                    const auto* copy = frame.size() == 1U ? std::get_if<Copy>(&frame.front()) : nullptr;
                    const auto* buffer = std::get_if<id<MTLBuffer>>(&output);
                    const bool direct = copy != nullptr && buffer != nullptr && *buffer == copy->destination && (*buffer).length == copy->source.length;
                    return direct ? digest_of(harness, copy->source)
                                  : test::metal::collected(frame | std::views::transform([&](const auto& command) {
                                        return harness.commit(std::span{&command, 1U}, residency).and_then([](const test::metal::Gpu_commit& made) { return made.wait(); });
                                    })).transform_error(described).and_then([&](const auto&) { return digest_of(harness, output); });
                };
                return test::metal::collected(compiled | std::views::transform(reference)).and_then([&](std::vector<std::uint64_t> expected) {
                    auto ordered = expected;
                    std::ranges::sort(ordered);
                    const bool distinct = expected.size() >= 2U && std::ranges::adjacent_find(ordered) == ordered.end();
                    return test::metal::require(distinct, test::metal::Compute_failure::readback, "Alternating frames must produce distinct output digests")
                        .transform_error(described)
                        .transform([&] {
                            Gpu_case{harness, compiled, std::move(expected), context.clock, std::move(residency), context.inspector.inspect_graph(compiled.front()), workload}.measure(state);
                        });
                });
            });
        });
}

// --- [SERVICES] ------------------------------------------------------------------------

auto Gpu_case::schedule(std::size_t repeats) -> void {
    repeats_ = repeats;
    batches_ = std::views::indices(frames_.size()) | std::views::transform([this](std::size_t start) {
        return std::views::iota(start, start + repeats_)
               | std::views::transform([this](std::size_t at) -> const auto& { return frames_[at % frames_.size()]; })
               | std::views::join
               | std::ranges::to<std::vector>();
    }) | std::ranges::to<std::vector>();
}

auto Gpu_case::step() -> std::expected<double, std::string> {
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
                std::ranges::for_each(timing.spans, [&totals](const Pass_timing& item) { totals.spans[sanitized_metric_label(item.label)] += item.ns; });
            });
            return ordered ? std::expected<double, std::string>{timing.gpu.seconds() / static_cast<double>(frame_count)}
                           : std::unexpected{std::string{"Metal 4 commits overlapped, so their GPU intervals stretch each other"}};
        });
    });
}

auto Gpu_case::drain() -> std::expected<std::size_t, std::string> {
    const auto finished = pending_ ? pending_->commit.wait().transform_error(described).transform([last = pending_->last](const Commit_timing&) { return last; })
                                   : std::expected<std::size_t, std::string>{std::unexpect, "No GPU commit ran before the oracle"};
    pending_.reset();
    return finished;
}

auto Gpu_case::record_counters(benchmark::State& state, const Totals& totals, NSUInteger gpu_allocated_bytes) const -> void {
    const auto frames_divisor = static_cast<double>(std::max<std::size_t>(1U, totals.frames));
    const auto submissions_divisor = static_cast<double>(std::max<std::size_t>(1U, totals.submissions));
    const auto res_metrics = residency_.metrics();
    state.counters["encode_ns"] = benchmark::Counter{totals.encode_ns / frames_divisor};
    state.counters["cpu_wait_ns"] = benchmark::Counter{totals.cpu_wait_ns / frames_divisor};
    state.counters["gpu_stall_ns"] = benchmark::Counter{totals.gpu_stall_ns / submissions_divisor};
    state.counters["gpu_allocated_bytes"] = benchmark::Counter{static_cast<double>(gpu_allocated_bytes)};
    state.counters["resource_bytes"] = benchmark::Counter{static_cast<double>(res_metrics.resource_bytes + pipeline_.allocated_bytes)};
    state.counters["residency_ns"] = benchmark::Counter{res_metrics.residency_ns};
    state.counters["residency_bytes"] = benchmark::Counter{static_cast<double>(res_metrics.residency_bytes)};
    state.counters["residency_allocations"] = benchmark::Counter{static_cast<double>(res_metrics.allocation_count)};
    state.counters["max_threads_per_threadgroup"] = benchmark::Counter{static_cast<double>(pipeline_.max_threads_per_threadgroup)};
    state.counters["simd_width"] = benchmark::Counter{static_cast<double>(pipeline_.simd_width)};
    state.counters["occupancy_ratio"] = benchmark::Counter{pipeline_.occupancy_ratio};
    state.counters["threadgroup_bytes"] = benchmark::Counter{static_cast<double>(pipeline_.threadgroup_bytes)};
    state.counters["tile_bytes"] = benchmark::Counter{static_cast<double>(pipeline_.tile_bytes)};
    state.counters["pipeline_binary_bytes"] = benchmark::Counter{static_cast<double>(pipeline_.binary_bytes)};
    state.counters["pipeline_code_bytes"] = benchmark::Counter{static_cast<double>(pipeline_.code_bytes)};
    state.counters["pipeline_archive_bytes"] = benchmark::Counter{static_cast<double>(pipeline_.archive_bytes)};
    state.counters["pipeline_air_instructions"] = benchmark::Counter{static_cast<double>(pipeline_.air.total)};
    state.counters["pipeline_alu_instructions"] = benchmark::Counter{static_cast<double>(pipeline_.air.alu)};
    state.counters["pipeline_texture_instructions"] = benchmark::Counter{static_cast<double>(pipeline_.air.texture)};
    state.counters["pipeline_memory_instructions"] = benchmark::Counter{static_cast<double>(pipeline_.air.memory)};
    std::ranges::for_each(totals.spans, [&, kind = workload_.mode == Commit_mode::pass_timestamps ? "pass" : "stage"](const auto& span) {
        state.counters[std::format("{}_{}_ns", kind, span.first)] = benchmark::Counter{span.second / frames_divisor};
    });
    const std::array workloads{
        std::pair{
            workload_.pixels,
            +[](benchmark::State& measured, std::size_t pixels) {
                measured.counters["mpix_per_sec"] = benchmark::Counter{static_cast<double>(measured.iterations()) * static_cast<double>(pixels) / 1.0e6, benchmark::Counter::kIsRate};
            }
        },
        std::pair{workload_.bytes, +[](benchmark::State& measured, std::size_t bytes) { measured.SetBytesProcessed(measured.iterations() * static_cast<std::int64_t>(bytes)); }},
        std::pair{workload_.complexity, +[](benchmark::State& measured, std::size_t complexity) { measured.SetComplexityN(static_cast<benchmark::ComplexityN>(complexity)); }}
    };
    std::ranges::for_each(workloads | std::views::filter([](const auto& row) { return row.first > 0U; }), [&state](const auto& row) { row.second(state, row.first); });
}

auto Gpu_case::measure(benchmark::State& state) -> void {
    auto submit = [this] { return step(); };
    const auto frequency = static_cast<double>([harness_.device() queryTimestampFrequency]);
    recorded_.reset();
    schedule(1U);
    const auto warmed = frequency == 0.0 ? std::expected<double, std::string>{std::unexpect, "Metal did not report a GPU timestamp frequency"}
                                         : settle(submit).and_then([&](double seconds) -> std::expected<double, std::string> {
                                               const auto ticks = frequency * seconds;
                                               return ticks >= 0.5 && std::isfinite(ticks) ? [&] {
                                                   const auto minimum = static_cast<std::size_t>(std::ceil(timed_ticks / ticks));
                                                   const auto stride = frames_.size();
                                                   const auto repeats = 1U + ((minimum + stride - 2U) / stride) * stride;
                                                   schedule(repeats);
                                                   return repeats == 1U ? std::expected<double, std::string>{seconds} : settle(submit);
                                               }()
                                                                                           : std::expected<double, std::string>{std::unexpect, "GPU interval is shorter than one timestamp tick"};
                                           });
    NSUInteger allocated_delta = 0U;
    const auto matched = warmed
                             .transform_error([this](const std::string& failure) {
                                 return pending_
                                            ? drain()
                                                  .transform_error([&](const std::string& error) { return std::format("{} (waiting for the pending GPU commit also failed with {})", failure, error); })
                                                  .error_or(failure)
                                            : failure;
                             })
                             .and_then([&](double) {
                                 const NSUInteger allocated_before = harness_.device().currentAllocatedSize;
                                 recorded_.emplace();
                                 const auto measured = measure_gpu(state, submit);
                                 const auto drained = drain();
                                 const NSUInteger allocated_after = harness_.device().currentAllocatedSize;
                                 allocated_delta = allocated_after > allocated_before ? allocated_after - allocated_before : 0U;
                                 return measured.and_then([&] { return drained; });
                             })
                             .and_then([this](std::size_t frame) { return digest_of(harness_, workload_.output).transform([&](std::uint64_t value) { return value == expected_[frame]; }); });
    const bool ok = matched.value_or(false);
    verify_oracle(state, ok, matched ? std::string_view{"Batched GPU output differs from the independently completed passes"} : std::string_view{matched.error()});
    std::ranges::for_each(std::exchange(recorded_, std::nullopt) | std::views::filter([&state](const Totals&) { return !state.skipped(); }),
        [&](const Totals& totals) { record_counters(state, totals, allocated_delta); });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto record_gpu_context() -> void {
    describe("gpu", gpu_metrics);
    const auto described_by = [](id<MTLDevice> _Nonnull gpu) {
        const io_service_t accelerator = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AGXAccelerator"));
        const auto cores = registry_number(accelerator, CFSTR("gpu-core-count"));
        IOObjectRelease(accelerator);
        const auto name = std::format("{}", gpu.name.UTF8String);
        const auto counter = [sets = gpu.counterSets](MTLCommonCounterSet target) {
            return std::ranges::any_of(std::views::indices(sets.count), [=](NSUInteger index) { return [sets[index].name isEqualToString:target]; });
        };
        const auto sampling = [gpu](MTLCounterSamplingPoint point) { return static_cast<bool>([gpu supportsCounterSampling:point]); };
        return std::vector<std::pair<std::string, std::string>>{
            {"gpu", cores.transform([&name](long long count) { return std::format("{} {}-core", name, count); }).value_or(name)},
            {"gpu_arch", gpu.architecture.name.UTF8String},
            {"gpu_max_working_set_bytes", std::to_string(gpu.recommendedMaxWorkingSetSize)},
            {"gpu_max_threadgroup_bytes", std::to_string(gpu.maxThreadgroupMemoryLength)},
            {"gpu_timestamp_hz", std::to_string([gpu queryTimestampFrequency])},
            {"gpu_counter_sets", std::format("timestamp={:d},stage_utilization={:d},statistic={:d}",
                counter(MTLCommonCounterSetTimestamp), counter(MTLCommonCounterSetStageUtilization), counter(MTLCommonCounterSetStatistic))},
            {"gpu_counter_sampling", std::format("stage={:d},draw={:d},dispatch={:d},tile={:d},blit={:d}",
                sampling(MTLCounterSamplingPointAtStageBoundary), sampling(MTLCounterSamplingPointAtDrawBoundary),
                sampling(MTLCounterSamplingPointAtDispatchBoundary), sampling(MTLCounterSamplingPointAtTileDispatchBoundary),
                sampling(MTLCounterSamplingPointAtBlitBoundary))}
        };
    };
    std::ranges::for_each(test::metal::select_device().transform(described_by).value_or({}), [](const auto& row) { benchmark::AddCustomContext(row.first, row.second); });
}

}
