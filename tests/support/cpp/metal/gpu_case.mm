#include "metal/gpu_case.hpp"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <benchmark/benchmark_api.h>

#include <array>
#include <bit>
#include <format>
#include <memory>
#include <utility>

#include "bench/oracle.hpp"

namespace rasm::bench {

namespace {

using test::metal::Command;
using test::metal::Compute_harness;
using test::metal::Copy;
using test::metal::Gpu_interval;

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto digest_bytes(std::span<const std::byte> bytes) noexcept -> std::uint64_t {
    constexpr auto width = sizeof(std::uint64_t);
    const auto words = (bytes.size() / width) + (bytes.size() % width != 0 ? 1U : 0U);
    return std::ranges::fold_left(std::views::indices(words), mix_u64(digest_seed, bytes.size()), [bytes, width](std::uint64_t held, std::size_t index) {
        const auto offset = index * width;
        std::array<std::byte, width> word{};
        std::ranges::copy(bytes.subspan(offset, std::min(width, bytes.size() - offset)), word.begin());
        return mix_u64(held, std::bit_cast<std::uint64_t>(word));
    });
}

static_assert([] {
    std::array<std::byte, sizeof(std::uint64_t) + 1U> bytes{};
    const auto original = digest_bytes(bytes);
    const auto prefix = digest_bytes(std::span{bytes}.first<sizeof(std::uint64_t)>());
    bytes.back() = std::byte{1};
    return original != prefix && original != digest_bytes(bytes);
}());

auto digest_of(const Compute_harness& harness, const Gpu_case::Output& output) -> std::expected<std::uint64_t, std::string> {
    const test::metal::Overloaded digest{
        [&harness](id<MTLBuffer> buffer) -> std::expected<std::uint64_t, std::string> {
            return buffer != nil && buffer.device == harness.device() && buffer.storageMode == MTLStorageModeShared && buffer.contents != nullptr && buffer.length != 0
                       ? std::expected<std::uint64_t, std::string>{digest_bytes(test::metal::buffer_span<const std::byte>(static_cast<id<MTLBuffer> _Nonnull>(buffer)))}
                       : std::expected<std::uint64_t, std::string>{std::unexpect, "Expected a shared GPU output buffer on the dispatch device"};
        },
        [&harness](id<MTLTexture> texture) {
            return harness.read_texture<std::byte>(texture, texture.pixelFormat).transform_error(described).transform([](const std::vector<std::byte>& bytes) { return digest_bytes(bytes); });
        },
    };
    return output.visit(digest);
}

auto registry_number(io_registry_entry_t entry, CFStringRef key) -> std::optional<long long> {
    const std::unique_ptr<const void, decltype([](CFTypeRef held) noexcept { CFRelease(held); })> value{IORegistryEntryCreateCFProperty(entry, key, kCFAllocatorDefault, 0)};
    long long number{};
    return value && CFGetTypeID(value.get()) == CFNumberGetTypeID() && CFNumberGetValue(static_cast<CFNumberRef>(value.get()), kCFNumberLongLongType, &number) != 0 ? std::optional{number}
                                                                                                                                                                    : std::nullopt;
}

}

// --- [SERVICES] ------------------------------------------------------------------------

auto Gpu_case::open(const Compute_harness& harness, std::span<const std::vector<test::metal::Step>> frames, Output output) -> std::expected<Gpu_case, std::string> {
    return test::metal::collected(frames | std::views::transform([&harness](const std::vector<test::metal::Step>& frame) { return harness.compile(frame); }))
        .transform_error(described)
        .and_then([&](std::vector<std::vector<Command>> compiled) {
            const test::metal::Overloaded copied_source{
                [](const Copy& copy, id<MTLBuffer> buffer) { return buffer == copy.destination && copy.source.length == buffer.length ? copy.source : static_cast<id<MTLBuffer>>(nil); },
                [](const auto&, id<MTLBuffer>) { return static_cast<id<MTLBuffer>>(nil); },
                [](const auto&, id<MTLTexture>) { return static_cast<id<MTLBuffer>>(nil); },
            };
            return test::metal::collected(compiled | std::views::transform([&](const std::vector<Command>& frame) {
                const id<MTLBuffer> source = frame.size() == 1U ? std::visit(copied_source, frame.front(), output) : nil;
                return source != nil ? digest_of(harness, Output{source})
                                     : harness.commit(frame).and_then([](const test::metal::Gpu_commit& made) { return made.wait(); }).transform_error(described).and_then([&](Gpu_interval) {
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
        return std::views::iota(start, start + repeats_)
               | std::views::transform([this](std::size_t at) -> const std::vector<Command>& { return frames_[at % frames_.size()]; })
               | std::views::join
               | std::ranges::to<std::vector>();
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
    const double frequency = static_cast<double>([harness_.device() queryTimestampFrequency]);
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
    const auto matched = warmed
                             .transform_error([this](const std::string& failure) {
                                 return pending_
                                            ? drain()
                                                  .transform_error([&](const std::string& error) { return std::format("{} (waiting for the pending GPU commit also failed with {})", failure, error); })
                                                  .error_or(failure)
                                            : failure;
                             })
                             .and_then([&](double) {
                                 measure_gpu(state, submit);
                                 return drain();
                             })
                             .and_then([this](std::size_t frame) { return digest_of(harness_, output_).transform([&](std::uint64_t value) { return value == expected_[frame]; }); });
    verify_oracle(state, matched.value_or(false), matched ? std::string_view{"GPU output differs from the digest its frame produced before warmup"} : std::string_view{matched.error()});
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto record_gpu_context(id<MTLDevice> _Nonnull device) -> void {
    const io_service_t accelerator = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AGXAccelerator"));
    const auto cores = accelerator == IO_OBJECT_NULL ? std::nullopt : registry_number(accelerator, CFSTR("gpu-core-count"));
    accelerator == IO_OBJECT_NULL ? void() : static_cast<void>(IOObjectRelease(accelerator));
    const char* const name = device.name.UTF8String;
    const auto label = name == nullptr ? std::string_view{"Metal"} : std::string_view{name};
    benchmark::AddCustomContext("gpu", cores.transform([label](long long count) { return std::format("{} {}-core", label, count); }).value_or(std::string{label}));
}

}
