#include "metal/runner.hpp"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/counter.h>
#include <benchmark/state.h>
#include <benchmark/types.h>
#include <stdckdint.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cctype>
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
    Metric{.name = "pipeline_archive_bytes", .budget = Budget::ceiling, .sampling = Sampling::exact, .unit = Unit::bytes},
    Metric{.name = "threadgroup_bytes", .budget = Budget::ceiling, .sampling = Sampling::exact, .unit = Unit::bytes},
    Metric{.name = "render_imageblock_sample_bytes", .budget = Budget::ceiling, .sampling = Sampling::exact, .unit = Unit::bytes},
    Metric{.name = "pipeline_allocated_bytes", .sampling = Sampling::context, .unit = Unit::bytes},
    Metric{.name = "residency_member_bytes", .sampling = Sampling::context, .unit = Unit::bytes},
    Metric{.name = "residency_bytes", .sampling = Sampling::context, .unit = Unit::bytes},
    Metric{.name = "residency_allocations", .sampling = Sampling::context},
    Metric{.name = "max_threads_per_threadgroup", .polarity = Polarity::higher, .sampling = Sampling::context},
    Metric{.name = "simd_width", .polarity = Polarity::higher, .sampling = Sampling::context},
    Metric{.name = "threadgroup_limit_ratio", .sampling = Sampling::context},
    Metric{.name = "mpix_per_sec", .polarity = Polarity::higher, .sampling = Sampling::context, .unit = Unit::megapixels_per_second}
};

// --- [MODELS] --------------------------------------------------------------------------

struct Context_entry {
    std::string key;
    std::string value;
};

// --- [SERVICES] ------------------------------------------------------------------------

class Gpu_session {
public:
    Gpu_session(const Compute_harness& harness [[clang::lifetimebound]],
        const std::vector<std::vector<std::variant<test::metal::Kernel, test::metal::Fill, test::metal::Copy, test::metal::Compiled_render>>>& frames [[clang::lifetimebound]],
        std::span<const std::uint64_t> expected,
        const std::function<std::chrono::steady_clock::time_point()>& clock [[clang::lifetimebound]],
        test::metal::Residency_scope residency,
        const Gpu_workload& workload [[clang::lifetimebound]])
        : harness_{harness}, frames_{frames}, expected_{expected}, clock_{clock}, residency_{std::move(residency)}, workload_{workload} {}

    Gpu_session(Gpu_session&&) = delete;
    auto operator=(Gpu_session&&) -> Gpu_session& = delete;

    auto measure(benchmark::State& state, test::metal::Pipeline_inspector& inspector) -> std::expected<void, std::string>;

private:
    struct Submission {
        test::metal::Gpu_commit commit;
        std::size_t first;
        std::size_t frames;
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
        const auto ordered = std::views::indices(repeats + frames_.size() - 1U) | std::views::transform([this](std::size_t at) -> const auto& { return frames_[at % frames_.size()]; });
        offsets_.resize(ordered.size() + 1U);
        std::transform_inclusive_scan(ordered.begin(), ordered.end(), offsets_.begin() + 1, std::plus<>{}, std::ranges::size, 0UZ);
        commands_.reserve(offsets_.back());
        commands_.assign_range(ordered | std::views::join);
    }

    auto batch_at(std::size_t start) const noexcept { return std::span{commands_}.subspan(offsets_[start], offsets_[start + repeats_] - offsets_[start]); }

    auto last_frame(const Submission& submission) const noexcept -> std::size_t { return (submission.first + submission.frames - 1U) % frames_.size(); }

    auto submit() -> std::expected<Submission, std::string> {
        const auto first = next_;
        return harness_.commit(batch_at(first), residency_, workload_.mode, clock_)
            .transform_error([first](const auto& error) { return std::format("Could not submit GPU batch starting at frame {}. {}", first, described(error)); })
            .transform([this, first](test::metal::Gpu_commit made) {
                next_ = (first + repeats_) % frames_.size();
                return Submission{.commit = std::move(made), .first = first, .frames = repeats_};
            });
    }

    auto finish(const Submission& submission) -> std::expected<double, std::string> {
        return submission.commit.wait()
            .transform_error([&](const auto& error) { return std::format("GPU batch starting at frame {} did not complete. {}", submission.first, described(error)); })
            .and_then([&](const Commit_timing& timing) -> std::expected<double, std::string> {
                if (timing.gpu.start < previous_end_) {
                    return std::unexpected{std::format("GPU batch starting at frame {} overlapped the previous submission", submission.first)};
                }
                if (!std::isfinite(timing.encode_ns) || timing.encode_ns < 0.0 || !std::isfinite(timing.cpu_wait_ns) || timing.cpu_wait_ns < 0.0) {
                    return std::unexpected{std::format("GPU batch starting at frame {} returned invalid host timing", submission.first)};
                }
                const double stall_ns = previous_end_ > 0.0 ? (timing.gpu.start - previous_end_) * 1.0e9 : 0.0;
                previous_end_ = timing.gpu.end;
                std::ranges::for_each(recorded_, [&](Totals& totals) {
                    totals.encode_ns += timing.encode_ns;
                    totals.cpu_wait_ns += timing.cpu_wait_ns;
                    totals.gpu_stall_ns += stall_ns;
                    totals.frames += submission.frames;
                    totals.submissions += 1U;
                    std::ranges::for_each(timing.spans, [&totals](const Pass_timing& item) { totals.spans[item.label] += item.ns; });
                });
                return timing.gpu.seconds();
            });
    }

    auto step() -> std::expected<double, std::string> {
        const auto primed = pending_ ? std::expected<void, std::string>{} : submit().transform([this](Submission made) { pending_.emplace(std::move(made)); });
        return primed.and_then([this] { return submit(); }).and_then([this](Submission fresh) {
            const auto earlier = std::exchange(pending_, std::move(fresh));
            return finish(*earlier);
        });
    }

    auto drain() -> std::expected<std::size_t, std::string> {
        const auto pending = std::exchange(pending_, std::nullopt);
        return pending ? finish(*pending).transform([&](double) { return last_frame(*pending); })
                       : std::expected<std::size_t, std::string>{std::unexpect, "No GPU commit ran before the oracle"};
    }

    auto check_output(std::size_t frame) const -> std::expected<void, std::string>;

    auto record_counters(benchmark::State& state, const Totals& totals, const Pipeline_metrics& pipeline, NSUInteger gpu_allocated_bytes) const -> void {
        const auto frames_divisor = static_cast<double>(std::max<std::size_t>(1U, totals.frames));
        const auto submissions_divisor = static_cast<double>(std::max<std::size_t>(1U, totals.submissions));
        const auto res_metrics = residency_.metrics();
        state.counters["encode_ns"] = benchmark::Counter{totals.encode_ns / frames_divisor};
        state.counters["cpu_wait_ns"] = benchmark::Counter{totals.cpu_wait_ns / frames_divisor};
        state.counters["gpu_stall_ns"] = benchmark::Counter{totals.gpu_stall_ns / submissions_divisor};
        state.counters["gpu_allocated_bytes"] = benchmark::Counter{static_cast<double>(gpu_allocated_bytes)};
        state.counters["gpu_passes"] = benchmark::Counter{static_cast<double>(offsets_[frames_.size()]) / static_cast<double>(frames_.size())};
        state.counters["pipeline_allocated_bytes"] = benchmark::Counter{static_cast<double>(pipeline.allocated_bytes)};
        state.counters["residency_member_bytes"] = benchmark::Counter{static_cast<double>(res_metrics.resource_bytes)};
        state.counters["residency_bytes"] = benchmark::Counter{static_cast<double>(res_metrics.residency_bytes)};
        state.counters["residency_allocations"] = benchmark::Counter{static_cast<double>(res_metrics.allocation_count)};
        state.counters["max_threads_per_threadgroup"] = benchmark::Counter{static_cast<double>(pipeline.max_threads_per_threadgroup)};
        state.counters["simd_width"] = benchmark::Counter{static_cast<double>(pipeline.simd_width)};
        state.counters["threadgroup_limit_ratio"] = benchmark::Counter{pipeline.threadgroup_limit_ratio};
        state.counters["threadgroup_bytes"] = benchmark::Counter{static_cast<double>(pipeline.threadgroup_bytes)};
        state.counters["render_imageblock_sample_bytes"] = benchmark::Counter{static_cast<double>(pipeline.render_imageblock_sample_bytes)};
        state.counters["pipeline_archive_bytes"] = benchmark::Counter{static_cast<double>(pipeline.archive_bytes)};
        std::ranges::for_each(totals.spans, [&, kind = workload_.mode == Commit_mode::pass_timestamps ? "pass" : "stage"](const auto& span) {
            const auto label = span.first | std::views::transform([](char ch) {
                const auto byte = static_cast<unsigned char>(ch);
                return std::isalnum(byte) != 0 ? static_cast<char>(std::tolower(byte)) : '_';
            }) | std::ranges::to<std::string>();
            state.counters[std::format("{}_{}_ns", kind, label)].value += span.second / frames_divisor;
        });
        record_throughput(state, workload_.pixels, workload_.bytes, workload_.complexity);
    }

    const test::metal::Compute_harness& harness_;
    const std::vector<std::vector<std::variant<test::metal::Kernel, test::metal::Fill, test::metal::Copy, test::metal::Compiled_render>>>& frames_;
    std::span<const std::uint64_t> expected_;
    const std::function<std::chrono::steady_clock::time_point()>& clock_;
    test::metal::Residency_scope residency_;
    const Gpu_workload& workload_;
    std::vector<std::variant<test::metal::Kernel, test::metal::Fill, test::metal::Copy, test::metal::Compiled_render>> commands_{};
    std::vector<std::size_t> offsets_{};
    std::optional<Submission> pending_{};
    std::size_t repeats_{};
    std::size_t next_{};
    double previous_end_{};
    std::optional<Totals> recorded_{};
};

auto Gpu_session::measure(benchmark::State& state, test::metal::Pipeline_inspector& inspector) -> std::expected<void, std::string> {
    const auto sample = [this] { return step(); };
    const NSUInteger frequency_hz = [harness_.device() queryTimestampFrequency];
    if (frequency_hz == 0U) {
        return std::unexpected{std::string{"Metal did not report a GPU timestamp frequency"}};
    }
    schedule(1U);
    const auto warmed = settle(sample).and_then([&, frequency = static_cast<double>(frequency_hz)](double seconds) -> std::expected<double, std::string> {
        const auto ticks = frequency * seconds;
        if (!std::isfinite(ticks) || ticks < 0.5) {
            return std::unexpected{std::string{"GPU timestamp interval is too short to size timed submissions"}};
        }
        const auto minimum = static_cast<std::size_t>(std::ceil(timed_ticks / ticks));
        if (minimum == 1U) {
            return seconds;
        }
        const auto candidates = std::views::iota(minimum, minimum + frames_.size());
        const auto coprime = std::ranges::find_if(candidates, [size = frames_.size()](std::size_t count) { return std::gcd(count, size) == 1U; });
        return drain().and_then([&](std::size_t) {
            schedule(*coprime);
            return settle(sample);
        });
    });
    return warmed
        .transform_error([this](const std::string& failure) {
            const auto drained = pending_ ? drain() : std::expected<std::size_t, std::string>{0UZ};
            return drained ? failure : std::format("{} (waiting for the pending GPU commit also failed with {})", failure, drained.error());
        })
        .and_then([&](double) {
            const NSUInteger allocated_before = harness_.device().currentAllocatedSize;
            recorded_.emplace();
            const auto measured = measure_gpu(state, static_cast<benchmark::IterationCount>(repeats_), sample, clock_);
            const auto totals = std::exchange(recorded_, std::nullopt);
            const auto drained = drain();
            const NSUInteger allocated_after = harness_.device().currentAllocatedSize;
            const auto replay = [&] {
                return submit().and_then([&](const Submission& made) { return finish(made).and_then([&](double) { return check_output(last_frame(made)); }); });
            };
            return measured.and_then([&] { return drained; })
                .and_then([&](std::size_t last) {
                    return std::ranges::fold_left(std::views::indices(frames_.size() - 1U), check_output(last), [&](auto checked, std::size_t) {
                        return std::move(checked).and_then(replay);
                    });
                })
                .and_then([&] {
                    const auto cycle = std::span{commands_}.first(offsets_[frames_.size()]);
                    const auto allocation_growth = allocated_after - std::min(allocated_before, allocated_after);
                    return inspector.inspect_graph(cycle)
                        .transform_error([](test::metal::Compute_error error) { return std::move(error.detail); })
                        .transform([&](const Pipeline_metrics& pipeline) {
                            record_digest(state, digest(expected_));
                            record_counters(state, *totals, pipeline, allocation_growth);
                        });
                });
        });
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename Scalar>
auto all_finite(std::span<const std::byte> bytes) noexcept -> bool {
    const std::size_t count = bytes.size() / sizeof(Scalar);
    return bytes.size() % sizeof(Scalar) == 0U && std::ranges::all_of(std::views::indices(count), [bytes](std::size_t at) {
        std::array<std::byte, sizeof(Scalar)> field{};
        std::ranges::copy(bytes.subspan(at * sizeof(Scalar), sizeof(Scalar)), field.begin());
        return std::isfinite(static_cast<float>(std::bit_cast<Scalar>(field)));
    });
}

auto finite_texels(MTLPixelFormat format, std::span<const std::byte> bytes) noexcept -> bool {
    constexpr std::array singles{MTLPixelFormatR32Float, MTLPixelFormatRG32Float, MTLPixelFormatRGB32Float, MTLPixelFormatRGBA32Float, MTLPixelFormatDepth32Float};
    constexpr std::array halves{MTLPixelFormatR16Float, MTLPixelFormatRG16Float, MTLPixelFormatRGB16Float, MTLPixelFormatRGBA16Float};
    return std::ranges::contains(singles, format) ? all_finite<float>(bytes) : !std::ranges::contains(halves, format) || all_finite<_Float16>(bytes);
}

auto verified_digest(const Compute_harness& harness, const std::variant<id<MTLBuffer>, id<MTLTexture>>& output, std::optional<std::uint64_t> reference = {}) -> std::expected<std::uint64_t, std::string> {
    const Overloaded digested{
        [&harness](id<MTLBuffer> buffer) -> std::expected<std::uint64_t, std::string> {
            const auto bytes =
                buffer != nil && buffer.device == harness.device() ? test::metal::buffer_span<const std::byte>(static_cast<id<MTLBuffer> _Nonnull>(buffer)) : std::span<const std::byte>{};
            return bytes.empty() ? std::expected<std::uint64_t, std::string>{std::unexpect, "Expected a nonempty shared GPU output buffer on the dispatch device"}
                                 : std::expected<std::uint64_t, std::string>{digest(bytes)};
        },
        [&harness, reference](id<MTLTexture> texture) -> std::expected<std::uint64_t, std::string> {
            return harness.read_texture<std::byte>(texture).transform_error(described).and_then([texture, reference](const std::vector<std::byte>& bytes) -> std::expected<std::uint64_t, std::string> {
                const auto hash = digest(bytes);
                return reference == hash || finite_texels(texture.pixelFormat, bytes) ? std::expected<std::uint64_t, std::string>{hash}
                                                                                     : std::unexpected{std::string{"GPU output texture contains non-finite values"}};
            });
        }
    };
    return output.visit(digested);
}

auto Gpu_session::check_output(std::size_t frame) const -> std::expected<void, std::string> {
    const auto wanted = expected_[frame];
    return verified_digest(harness_, workload_.output, wanted)
        .transform_error([frame](const auto& error) { return std::format("Could not read GPU frame {}. {}", frame, error); })
        .and_then([=](std::uint64_t actual) -> std::expected<void, std::string> {
            return actual == wanted ? std::expected<void, std::string>{} : std::unexpected{std::format("Expected GPU frame {} digest {:016x}, read {:016x}", frame, wanted, actual)};
        });
}

auto registry_number(io_registry_entry_t entry, CFStringRef key) -> std::optional<long long> {
    const std::unique_ptr<const void, decltype([](CFTypeRef held) noexcept { CFRelease(held); })> value{IORegistryEntryCreateCFProperty(entry, key, kCFAllocatorDefault, 0)};
    long long number{};
    return value && CFGetTypeID(value.get()) == CFNumberGetTypeID() && CFNumberGetValue(static_cast<CFNumberRef>(value.get()), kCFNumberLongLongType, &number) != 0 ? std::optional{number}
                                                                                                                                                                    : std::nullopt;
}

}

auto open_context(const std::filesystem::path& metallib, std::function<std::chrono::steady_clock::time_point()> now_fn) -> std::expected<std::shared_ptr<Bench_context>, std::string> {
    if (!now_fn) {
        return std::unexpected{std::string{"GPU benchmark requires a host clock"}};
    }
    return test::metal::Compute_harness::open(metallib).transform_error(described).transform([&now_fn](test::metal::Compute_harness harness) {
        auto inspector = test::metal::Pipeline_inspector::open(harness);
        return std::make_shared<Bench_context>(Bench_context{.harness = std::move(harness), .inspector = std::move(inspector), .clock = std::move(now_fn)});
    });
}

auto extent_of(const benchmark::State& state) -> Extent { return {.width = static_cast<std::uint32_t>(state.range(0)), .height = static_cast<std::uint32_t>(state.range(1))}; }

auto record_throughput(benchmark::State& state, std::size_t pixels, std::size_t bytes, std::size_t complexity) -> void {
    if (state.skipped()) {
        return;
    }
    std::int64_t processed_bytes{};
    if (!std::in_range<benchmark::ComplexityN>(complexity) || ckd_mul(&processed_bytes, state.iterations(), bytes)) {
        state.SkipWithError("GPU throughput counts are out of range");
        return;
    }
    if (pixels > 0U) {
        state.counters["mpix_per_sec"] = benchmark::Counter{static_cast<double>(pixels) / 1.0e6, benchmark::Counter::kIsIterationInvariantRate};
    }
    if (bytes > 0U) {
        state.counters["gpu_bytes"] = benchmark::Counter{static_cast<double>(bytes)};
        state.SetBytesProcessed(processed_bytes);
    }
    if (complexity > 0U) {
        state.SetComplexityN(static_cast<benchmark::ComplexityN>(complexity));
    }
}

auto measure_frames(benchmark::State& state, Bench_context& context, const Gpu_workload& workload) -> std::expected<void, std::string> {
    const auto& harness = context.harness;
    const auto& output = workload.output;
    const auto ready = test::metal::require(
        workload.frames.size() >= 2U && std::ranges::none_of(workload.frames, std::ranges::empty), test::metal::Compute_failure::command, "Expected at least two nonempty alternating GPU frames");
    return ready.transform_error(described)
        .and_then([&] {
            return test::metal::collected(std::views::indices(workload.frames.size()) | std::views::transform([&](std::size_t index) {
                return harness.compile(workload.frames[index]).transform_error([index](const auto& error) { return std::format("Could not compile GPU frame {}. {}", index, described(error)); });
            }));
        })
        .and_then([&](const auto& compiled) {
            return harness.residency_scope(compiled).transform_error(described).and_then([&](test::metal::Residency_scope residency) {
                const auto reference = [&](std::size_t index) {
                    const auto& frame = compiled[index];
                    const auto completed = std::ranges::fold_left(std::views::indices(frame.size()), std::expected<void, std::string>{}, [&](auto outcome, std::size_t step) {
                        return outcome.and_then([&] {
                            return harness.commit(std::span{frame}.subspan(step, 1U), residency)
                                .and_then([](const test::metal::Gpu_commit& made) { return made.wait(); })
                                .transform([](const Commit_timing&) {})
                                .transform_error([&](const auto& error) { return std::format("GPU reference frame {}, command {} failed with {}", index, step, described(error)); });
                        });
                    });
                    return completed.and_then(
                        [&] { return verified_digest(harness, output).transform_error([&](const std::string& error) { return std::format("GPU reference frame {} failed with {}", index, error); }); });
                };
                return test::metal::collected(std::views::indices(compiled.size()) | std::views::transform(reference)).and_then([&](const std::vector<std::uint64_t>& expected) {
                    auto ordered = expected;
                    std::ranges::sort(ordered);
                    const bool distinct = std::ranges::adjacent_find(ordered) == ordered.end();
                    return test::metal::require(distinct, test::metal::Compute_failure::readback, "Alternating frames must produce distinct output digests").transform_error(described).and_then([&] {
                        return Gpu_session{harness, compiled, expected, context.clock, std::move(residency), workload}.measure(state, context.inspector);
                    });
                });
            });
        });
}

auto record_gpu_context() -> void {
    describe("gpu", gpu_metrics);
    const auto described_by = [](id<MTLDevice> _Nonnull gpu) {
        const io_service_t accelerator = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(gpu.registryID));
        const auto cores = accelerator == IO_OBJECT_NULL ? std::nullopt : registry_number(accelerator, CFSTR("gpu-core-count"));
        if (accelerator != IO_OBJECT_NULL) {
            IOObjectRelease(accelerator);
        }
        const auto counter = [sets = gpu.counterSets](MTLCommonCounterSet target) {
            return std::ranges::any_of(std::views::indices(sets.count), [=](NSUInteger index) { return [sets[index].name isEqualToString:target]; });
        };
        const auto sampling = [gpu](MTLCounterSamplingPoint point) { return static_cast<bool>([gpu supportsCounterSampling:point]); };
        return std::vector<Context_entry>{
            {.key = "gpu", .value = cores ? std::format("{} {}-core", gpu.name.UTF8String, *cores) : std::format("{}", gpu.name.UTF8String)},
            {.key = "gpu_arch", .value = std::format("{}", gpu.architecture.name.UTF8String)},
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
