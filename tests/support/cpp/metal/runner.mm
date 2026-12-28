#include "runner.hpp"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/counter.h>
#include <benchmark/state.h>
#include <benchmark/types.h>

#include <algorithm>
#include <array>
#include <cctype>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <filesystem>
#include <format>
#include <functional>
#include <iterator>
#include <map>
#include <memory>
#include <numeric>
#include <optional>
#include <ranges>
#include <set>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <variant>
#include <vector>

#include "bench/metric.hpp"
#include "bench/results.hpp"
#include "bench/runner.hpp"
#include "compute.hpp"
#include "data/outcomes/overloaded.hpp"
#include "data/outcomes/traversal.hpp"
#include "graphics/imaging/pixel_format.h"
#include "pipeline_metrics.hpp"

namespace bench {

namespace {

using data::outcomes::each;
using data::outcomes::Overloaded;
using data::outcomes::traverse;
using test::metal::Commit_mode;
using test::metal::Commit_timing;
using test::metal::Compiled_command;
using test::metal::Compute_error;
using test::metal::Compute_failure;
using test::metal::Compute_harness;
using test::metal::Pass_timing;
using test::metal::Pipeline_metrics;

// --- [VALUES] --------------------------------------------------------------------------

constexpr double timed_ticks = 1000.0;

// --- [TYPES] ---------------------------------------------------------------------------

class Gpu_session {
public:
    Gpu_session(const Compute_harness& harness [[clang::lifetimebound]],
        const std::vector<std::vector<Compiled_command>>& frames,
        std::span<const std::uint64_t> expected [[clang::lifetimebound]],
        test::metal::Residency_scope residency,
        const Gpu_workload& workload [[clang::lifetimebound]])
        : harness_{harness}, expected_{expected}, residency_{std::move(residency)}, workload_{workload}, commands_{frames | std::views::join | std::ranges::to<std::vector>()} {
        std::transform_exclusive_scan(frames.begin(), frames.end(), std::back_inserter(offsets_), 0UZ, std::plus{}, std::ranges::size);
    }

    Gpu_session(Gpu_session&&) = delete;
    auto operator=(Gpu_session&&) -> Gpu_session& = delete;

    auto measure(benchmark::State& state, test::metal::Pipeline_inspector& inspector) -> std::expected<void, std::string>;

private:
    struct Submission {
        test::metal::Gpu_commit commit;
        std::size_t first;
    };

    struct Totals {
        double encode_ns{};
        double cpu_wait_ns{};
        double gpu_stall_ns{};
        std::size_t submissions{};
        std::map<std::string, double, std::less<>> spans{};
    };

    auto commands_before(std::size_t frame) const -> std::size_t { return frame / expected_.size() * commands_.size() + offsets_[frame % expected_.size()]; }

    auto submit() -> std::expected<Submission, std::string> {
        const auto start = commands_before(next_);
        return harness_.commit(commands_, start, commands_before(next_ + repeats_) - start, residency_, workload_.mode)
            .transform_error([this](const Compute_error& error) { return std::format("Could not submit the GPU batch starting at frame {}. {}", next_, error.detail); })
            .transform([this](test::metal::Gpu_commit made) { return Submission{.commit = std::move(made), .first = std::exchange(next_, (next_ + repeats_) % expected_.size())}; });
    }

    auto finish(const Submission& submission) -> std::expected<double, std::string> {
        return submission.commit.wait()
            .and_then([this](const Commit_timing& timing) {
                return test::metal::require(timing.gpu.start >= previous_end_, Compute_failure::timestamp, "It overlapped the submission before it").transform([&] {
                    const auto previous = std::exchange(previous_end_, timing.gpu.end);
                    totals_.encode_ns += timing.encode_ns;
                    totals_.cpu_wait_ns += timing.cpu_wait_ns;
                    totals_.gpu_stall_ns += previous > 0.0 ? (timing.gpu.start - previous) * 1.0e9 : 0.0;
                    totals_.submissions += 1U;
                    std::ranges::for_each(timing.spans, [this](const Pass_timing& span) { totals_.spans[span.label] += span.ns; });
                    return timing.gpu.seconds();
                });
            })
            .transform_error([&](const Compute_error& error) { return std::format("The GPU batch starting at frame {} did not complete. {}", submission.first, error.detail); });
    }

    auto step() -> std::expected<double, std::string> {
        const auto primed = pending_ ? std::expected<void, std::string>{} : submit().transform([this](Submission made) { pending_.emplace(std::move(made)); });
        return primed.and_then([this] { return submit(); }).and_then([this](Submission fresh) { return finish(*std::exchange(pending_, std::move(fresh))); });
    }

    auto drain() -> std::expected<void, std::string> {
        return each(std::exchange(pending_, std::nullopt), [this](const Submission& last) { return finish(last).transform([](double) static {}); });
    }

    auto lengthen(double seconds) -> std::expected<void, std::string> {
        const auto ticks = seconds * static_cast<double>([harness_.device() queryTimestampFrequency]);
        const auto resize = [&] {
            const auto counts = std::views::iota(static_cast<std::size_t>(std::ceil(timed_ticks / ticks)));
            repeats_ = *std::ranges::find_if(counts, [this](std::size_t count) { return std::gcd(count, expected_.size()) == 1U; });
            return settle([this] { return step(); }).transform([](double) static {});
        };
        return ticks >= timed_ticks ? std::expected<void, std::string>{}
               : ticks < 0.5        ? std::unexpected{std::string{"GPU timestamp interval is too short to size timed submissions"}}
                                    : drain().and_then(resize);
    }

    auto check_output() const -> std::expected<void, std::string>;

    auto record_counters(benchmark::State& state, const Totals& totals, const Pipeline_metrics& pipeline, NSUInteger allocated_bytes) const -> void {
        const auto submissions = static_cast<double>(totals.submissions);
        const auto frames = submissions * static_cast<double>(repeats_);
        state.counters["encode_ns"] = benchmark::Counter{totals.encode_ns / frames};
        state.counters["cpu_wait_ns"] = benchmark::Counter{totals.cpu_wait_ns / frames};
        state.counters["gpu_stall_ns"] = benchmark::Counter{totals.gpu_stall_ns / submissions};
        state.counters["gpu_allocated_bytes"] = benchmark::Counter{static_cast<double>(allocated_bytes)};
        state.counters["gpu_passes"] = benchmark::Counter{static_cast<double>(commands_.size()) / static_cast<double>(expected_.size())};
        state.counters["threads_per_threadgroup"] = benchmark::Counter{static_cast<double>(pipeline.threads_per_threadgroup)};
        state.counters["threadgroup_bytes"] = benchmark::Counter{static_cast<double>(pipeline.threadgroup_bytes)};
        state.counters["render_imageblock_sample_bytes"] = benchmark::Counter{static_cast<double>(pipeline.render_imageblock_sample_bytes)};
        state.counters["pipeline_archive_bytes"] = benchmark::Counter{static_cast<double>(pipeline.archive_bytes)};
        std::ranges::for_each(totals.spans, [&, kind = workload_.mode == Commit_mode::pass_timestamps ? "pass" : "stage"](const auto& span) {
            const auto label = span.first
                               | std::views::transform([](unsigned char letter) static { return std::isalnum(letter) != 0 ? static_cast<char>(std::tolower(letter)) : '_'; })
                               | std::ranges::to<std::string>();
            state.counters[std::format("{}_{}_ns", kind, label)].value += span.second / frames;
        });
    }

    const Compute_harness& harness_;
    std::span<const std::uint64_t> expected_;
    test::metal::Residency_scope residency_;
    const Gpu_workload& workload_;
    const std::vector<Compiled_command> commands_;
    std::vector<std::size_t> offsets_{};
    std::optional<Submission> pending_{};
    std::size_t repeats_{1U};
    std::size_t next_{};
    double previous_end_{};
    Totals totals_{};
};

auto Gpu_session::measure(benchmark::State& state, test::metal::Pipeline_inspector& inspector) -> std::expected<void, std::string> {
    const auto sample = [this] { return step(); };
    NSUInteger allocated{};
    const auto measured = settle(sample).and_then([this](double seconds) { return lengthen(seconds); }).and_then([&] {
        totals_ = {};
        allocated = harness_.device().currentAllocatedSize;
        return measure_gpu(state, static_cast<benchmark::IterationCount>(repeats_), sample, [this] { return harness_.now(); });
    });
    const auto totals = totals_;
    const auto drained = drain();
    const auto growth = harness_.device().currentAllocatedSize - std::min(allocated, harness_.device().currentAllocatedSize);
    const auto replay = [this](std::size_t) { return submit().and_then([this](const Submission& made) { return finish(made); }).and_then([this](double) { return check_output(); }); };
    return measured.and_then([&] { return drained; })
        .and_then([this] { return check_output(); })
        .and_then([&] { return each(std::views::indices(expected_.size() - 1U), replay); })
        .and_then([&] { return inspector.inspect(commands_).transform_error(described); })
        .transform([&](const Pipeline_metrics& pipeline) {
            record_digest(state, digest(expected_));
            record_counters(state, totals, pipeline, growth);
        });
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto core_count(id<MTLDevice> _Nonnull gpu) -> std::string {
    const auto service = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(gpu.registryID));
    NSNumber* const cores = CFBridgingRelease(IORegistryEntryCreateCFProperty(service, CFSTR("gpu-core-count"), kCFAllocatorDefault, 0U));
    IOObjectRelease(service);
    return cores == nil ? std::string{} : std::format(" {}-core", cores.intValue);
}

}

auto record_gpu_context() -> void {
    describe("gpu",
        {{"*_ns", {.unit = Unit::nanoseconds}},
            {"gpu_allocated_bytes", {.budget = Budget::zero_tolerance, .sampling = Sampling::exact, .unit = Unit::bytes}},
            {"gpu_passes", {.budget = Budget::ceiling, .sampling = Sampling::exact}},
            {"pipeline_archive_bytes", {.budget = Budget::ceiling, .sampling = Sampling::exact, .unit = Unit::bytes}},
            {"threadgroup_bytes", {.budget = Budget::ceiling, .sampling = Sampling::exact, .unit = Unit::bytes}},
            {"render_imageblock_sample_bytes", {.budget = Budget::ceiling, .sampling = Sampling::exact, .unit = Unit::bytes}},
            {"threads_per_threadgroup", {.budget = Budget::ceiling, .polarity = Polarity::higher, .sampling = Sampling::exact}}});
    std::ranges::for_each(test::metal::default_device()
                              .transform([](id<MTLDevice> _Nonnull gpu) static {
                                  return std::map<std::string, std::string>{
                                      {"gpu", std::format("{}{}", gpu.name.UTF8String, core_count(gpu))},
                                      {"gpu_arch", gpu.architecture.name.UTF8String},
                                      {"gpu_max_working_set_bytes", std::to_string(gpu.recommendedMaxWorkingSetSize)},
                                      {"gpu_max_threadgroup_bytes", std::to_string(gpu.maxThreadgroupMemoryLength)},
                                      {"gpu_timestamp_hz", std::to_string([gpu queryTimestampFrequency])}
                                  };
                              })
                              .value_or({}),
        [](const auto& row) static { benchmark::AddCustomContext(row.first, row.second); });
}

auto open_context(std::function<std::chrono::steady_clock::time_point()> clock, std::filesystem::path (*scratch)(), const std::filesystem::path& metallib)
    -> std::expected<std::shared_ptr<Bench_context>, std::string> {
    return Compute_harness::open(metallib, nil, std::move(clock)).transform_error(described).transform([scratch](Compute_harness harness) {
        return std::make_shared<Bench_context>(Bench_context{.harness = std::move(harness), .inspector = test::metal::Pipeline_inspector{scratch()}});
    });
}

auto extent_of(const benchmark::State& state) -> Extent { return {.width = static_cast<std::uint32_t>(state.range(0)), .height = static_cast<std::uint32_t>(state.range(1))}; }

namespace {

template <typename Scalar>
auto finite(std::span<const std::byte> texels) -> bool {
    std::vector<Scalar> values(texels.size() / sizeof(Scalar));
    std::ranges::copy(texels, std::as_writable_bytes(std::span{values}).begin());
    return std::ranges::all_of(values, [](Scalar value) static { return std::isfinite(static_cast<float>(value)); });
}

auto output_bytes(const Compute_harness& harness, const Gpu_workload& workload) -> std::expected<std::vector<std::byte>, Compute_error> {
    return workload.output.visit(Overloaded{[&](id<MTLBuffer> buffer) { return harness.read<std::byte>(buffer); }, [&](id<MTLTexture> texture) { return harness.read_texture<std::byte>(texture); }});
}

auto reference_digest(const Compute_harness& harness, const Gpu_workload& workload) -> std::expected<std::uint64_t, Compute_error> {
    const auto component = workload.output.visit(
        Overloaded{[](id<MTLBuffer>) static { return MTLDataTypeNone; }, [](id<MTLTexture> texture) static { return pixel_format_layout(texture.pixelFormat, MTLBlitOptionNone).component; }});
    return output_bytes(harness, workload).and_then([component](const std::vector<std::byte>& bytes) {
        return test::metal::require((component != MTLDataTypeFloat || finite<float>(bytes)) && (component != MTLDataTypeHalf || finite<_Float16>(bytes)),
            Compute_failure::readback,
            "GPU output texture contains non-finite values")
            .transform([&bytes] { return digest(bytes); });
    });
}

auto Gpu_session::check_output() const -> std::expected<void, std::string> {
    const auto frame = (next_ + expected_.size() - 1U) % expected_.size();
    return output_bytes(harness_, workload_).transform_error(described).and_then([this, frame](const std::vector<std::byte>& bytes) -> std::expected<void, std::string> {
        const auto actual = digest(bytes);
        return actual == expected_[frame] ? std::expected<void, std::string>{} : std::unexpected{std::format("Expected GPU frame {} digest {:016x}, read {:016x}", frame, expected_[frame], actual)};
    });
}

}

auto measure_frames(benchmark::State& state, Bench_context& context, const Gpu_workload& workload) -> std::expected<void, std::string> {
    const auto& harness = context.harness;
    return test::metal::require(
        workload.frames.size() >= 2U && std::ranges::none_of(workload.frames, std::ranges::empty), Compute_failure::command, "Expected at least two nonempty alternating GPU frames")
        .and_then([&] { return traverse(workload.frames, [&](const auto& steps) { return harness.compile(steps); }); })
        .and_then([&](const std::vector<std::vector<Compiled_command>>& frames) {
            return harness.residency_scope(frames).and_then([&](const test::metal::Residency_scope& residency) {
                return traverse(frames, [&](const auto& frame) {
                    return harness.run(frame, residency).and_then([&](const Commit_timing&) { return reference_digest(harness, workload); });
                }).and_then([&](const std::vector<std::uint64_t>& expected) {
                    return test::metal::require(std::set(std::from_range, expected).size() == expected.size(), Compute_failure::readback, "Alternating frames must produce distinct output digests")
                        .transform([&] { return Gpu_session{harness, frames, expected, residency, workload}.measure(state, context.inspector); });
                });
            });
        })
        .transform_error(described)
        .and_then(std::identity{});
}

}
