#include "metal/gpu_case.hpp"

#include <benchmark/benchmark_api.h>
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>

#include <array>
#include <bit>
#include <format>
#include <memory>
#include <string_view>
#include <utility>

#include "bench/oracle.hpp"

namespace rasm::bench {

namespace {

using test::metal::Command;
using test::metal::Compute_harness;
using test::metal::Gpu_interval;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto digest_of(const Compute_harness& harness, const Gpu_case::Output& output) -> std::expected<std::uint64_t, std::string> {
    const test::metal::Overloaded read{
        [&harness](id<MTLBuffer> buffer) { return harness.read<std::byte>(buffer); },
        [&harness](id<MTLTexture> texture) { return harness.read_texture<std::byte>(texture, texture.pixelFormat); },
    };
    return std::visit(read, output).transform_error(described).transform([](const std::vector<std::byte>& bytes) {
        return std::ranges::fold_left(std::views::indices(bytes.size() / sizeof(std::uint64_t)), digest_seed, [&bytes](std::uint64_t held, std::size_t at) {
            std::array<std::byte, sizeof(std::uint64_t)> word{};
            std::ranges::copy(std::span{bytes}.subspan(at * word.size(), word.size()), word.begin());
            return mix_u64(held, std::bit_cast<std::uint64_t>(word));
        });
    });
}

auto registry_number(io_registry_entry_t entry, CFStringRef key) -> std::optional<long long> {
    const std::unique_ptr<const void, decltype([](CFTypeRef held) noexcept { CFRelease(held); })> value{IORegistryEntryCreateCFProperty(entry, key, kCFAllocatorDefault, 0)};
    long long number{};
    return value && CFGetTypeID(value.get()) == CFNumberGetTypeID() && CFNumberGetValue(static_cast<CFNumberRef>(value.get()), kCFNumberLongLongType, &number) ? std::optional{number} : std::nullopt;
}

}

// --- [SERVICES] ------------------------------------------------------------------------

auto Gpu_case::open(const Compute_harness& harness, std::span<const std::vector<test::metal::Step>> frames, Output output) -> std::expected<Gpu_case, std::string> {
    return test::metal::collected(frames | std::views::transform([&harness](const std::vector<test::metal::Step>& frame) { return harness.compile(frame); }))
        .transform_error(described)
        .and_then([&](std::vector<std::vector<Command>> compiled) {
            return test::metal::collected(compiled | std::views::transform([&](const std::vector<Command>& frame) {
                return harness.commit(frame).and_then([](const test::metal::Gpu_commit& made) { return made.wait(); }).transform_error(described).and_then([&](Gpu_interval) {
                    return digest_of(harness, output);
                });
            })).and_then([&](std::vector<std::uint64_t> expected) -> std::expected<Gpu_case, std::string> {
                auto ordered = expected;
                std::ranges::sort(ordered);
                return expected.size() >= 2U && std::ranges::adjacent_find(ordered) == ordered.end()
                           ? std::expected<Gpu_case, std::string>{Gpu_case{harness, std::move(compiled), std::move(output), std::move(expected)}}
                           : std::unexpected{std::string{"Alternating frames produced equal output digests, so a skipped dispatch would pass the oracle"}};
            });
        });
}

auto Gpu_case::schedule(std::size_t repeats) -> void {
    repeats_ = repeats;
    batches_ = std::views::indices(frames_.size()) | std::views::transform([this](std::size_t start) {
        return std::views::iota(start, start + repeats_) | std::views::transform([this](std::size_t at) -> const std::vector<Command>& { return frames_[at % frames_.size()]; })
               | std::views::join | std::ranges::to<std::vector>();
    }) | std::ranges::to<std::vector>();
}

auto Gpu_case::step() -> std::expected<double, std::string> {
    const auto submit = [this] {
        const std::size_t start = next_;
        next_ = (start + repeats_) % frames_.size();
        return harness_.commit(batches_[start]).transform_error(described).transform([&](test::metal::Gpu_commit made) {
            return Submission{.commit = std::move(made), .frames = repeats_, .last = (start + repeats_ - 1U) % frames_.size()};
        });
    };
    const auto primed = pending_ ? std::expected<void, std::string>{} : submit().transform([this](Submission made) { pending_.emplace(std::move(made)); });
    return primed.and_then(submit).and_then([this](Submission fresh) {
        const auto finished = pending_->commit.wait().transform_error(described);
        const auto frames = static_cast<double>(pending_->frames);
        pending_.emplace(std::move(fresh));
        return finished.and_then([this, frames](Gpu_interval interval) -> std::expected<double, std::string> {
            const bool ordered = interval.start >= previous_end_;
            previous_end_ = interval.end;
            return ordered ? std::expected<double, std::string>{interval.seconds() / frames} : std::unexpected{std::string{"Metal 4 commits overlapped, so their GPU intervals stretch each other"}};
        });
    });
}

auto Gpu_case::drain() -> std::expected<std::size_t, std::string> {
    const auto finished = pending_ ? pending_->commit.wait().transform_error(described).transform([last = pending_->last](Gpu_interval) { return last; })
                                   : std::expected<std::size_t, std::string>{std::unexpect, "No GPU commit ran before the oracle"};
    pending_.reset();
    return finished;
}

auto Gpu_case::measure(benchmark::State& state) -> void {
    auto submit = [this] { return step(); };
    const double shortest = timed_ticks / static_cast<double>([harness_.device() queryTimestampFrequency]);
    schedule(1U);
    const auto warmed = settle(submit).and_then([&](double seconds) {
        schedule(std::max(1UZ, static_cast<std::size_t>(std::ceil(shortest / seconds))));
        return repeats_ == 1U ? std::expected<double, std::string>{seconds} : settle(submit);
    });
    if (!warmed) {
        state.SkipWithError(warmed.error());
        static_cast<void>(drain());
        return;
    }
    measure_gpu(state, submit);
    const auto matched = drain().and_then([this](std::size_t frame) { return digest_of(harness_, output_).transform([&](std::uint64_t value) { return value == expected_[frame]; }); });
    verify_oracle(state, matched.value_or(false), matched ? std::string_view{"GPU output differs from the digest its frame produced before warmup"} : std::string_view{matched.error()});
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto record_gpu_context(id<MTLDevice> _Nonnull device) -> void {
    const io_service_t accelerator = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AGXAccelerator"));
    const auto cores = accelerator == IO_OBJECT_NULL ? std::nullopt : registry_number(accelerator, CFSTR("gpu-core-count"));
    static_cast<void>(IOObjectRelease(accelerator));
    benchmark::AddCustomContext("gpu", cores.transform([device](long long count) { return std::format("{} {}-core", device.name.UTF8String, count); }).value_or(std::string{device.name.UTF8String}));
}

auto record_pipeline_context(const Compute_harness& harness, std::span<const std::string_view> entries) -> void {
    std::ranges::for_each(entries, [&harness](std::string_view entry) {
        const std::array<test::metal::Step, 1> probe{test::metal::Dispatch{.entry = std::string{entry}, .grid = MTLSizeMake(1, 1, 1)}};
        static_cast<void>(harness.compile(probe).transform([entry](const std::vector<Command>& commands) {
            const id<MTLComputePipelineState> pipeline = std::get<test::metal::Kernel>(commands.front()).pipeline;
            benchmark::AddCustomContext(
                std::format("pipeline/{}", entry), std::format("{} threads, {} threadgroup bytes", pipeline.maxTotalThreadsPerThreadgroup, pipeline.staticThreadgroupMemoryLength));
        }));
    });
}

}
