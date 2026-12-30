#include "runner.hxx"

#include <benchmark/benchmark_api.h>
#include <benchmark/counter.h>
#include <benchmark/state.h>
#include <benchmark/sysinfo.h>
#include <benchmark/utils.h>
#include <cpptrace/basic.hpp>
#include <cpptrace/forward.hpp>
#include <cpptrace/utils.hpp>
#include <glaze/core/common.hpp>
#include <glaze/exceptions/json_exceptions.hpp>
#include <glaze/forward.hpp>
#include <xxhash.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <exception>
#include <expected>
#include <filesystem>
#include <format>
#include <functional>
#include <map>
#include <memory>
#include <new>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <variant>
#include <vector>

#include "counters.hxx"
#include "heap.hxx"
#include "host.hxx"
#include "metric.hxx"
#include "results.hxx"

// --- [TYPES] ---------------------------------------------------------------------------

template <>
struct glz::meta<bench::Budget> {
    using enum bench::Budget;
    static constexpr auto value = enumerate(latency, ceiling, "zero-tolerance", zero_tolerance, instructions);
};

template <>
struct glz::meta<bench::Polarity> {
    using enum bench::Polarity;
    static constexpr auto value = enumerate(lower, higher);
};

template <>
struct glz::meta<bench::Sampling> {
    using enum bench::Sampling;
    static constexpr auto value = enumerate(sampled, exact, context);
};

template <>
struct glz::meta<bench::Unit> {
    using enum bench::Unit;
    static constexpr auto value = enumerate("ns", nanoseconds, "nJ", nanojoules, bytes);
};

namespace bench {

namespace {

struct Published {
    std::string_view name;
    Metric metric;
    double Counters::* value;
    double (*per)(const Counters&, double) noexcept = [](const Counters&, double iterations) static noexcept { return iterations; };
};

constexpr std::array published{
    Published{.name = "instructions", .metric = {.budget = Budget::instructions}, .value = &Counters::instructions},
    Published{.name = "cycles", .metric = {}, .value = &Counters::cycles},
    Published{.name = "energy_nj", .metric = {.unit = Unit::nanojoules}, .value = &Counters::energy_nj},
    Published{
        .name = "p_core_ratio", .metric = {.sampling = Sampling::context}, .value = &Counters::performance_cycles, .per = [](const Counters& total, double) static noexcept { return total.cycles; }
    },
    Published{.name = "branch_misses", .metric = {.budget = Budget::ceiling}, .value = &Counters::branch_misses},
    Published{.name = "cache_misses", .metric = {.budget = Budget::ceiling}, .value = &Counters::cache_misses},
    Published{.name = "alloc_count", .metric = {.budget = Budget::zero_tolerance}, .value = &Counters::alloc_count},
    Published{.name = "alloc_bytes", .metric = {.budget = Budget::ceiling, .unit = Unit::bytes}, .value = &Counters::alloc_bytes},
    Published{.name = "live_bytes", .metric = {.budget = Budget::zero_tolerance, .unit = Unit::bytes}, .value = &Counters::live_bytes},
    Published{.name = "lock_contention", .metric = {.budget = Budget::ceiling}, .value = &Counters::lock_contention},
    Published{.name = "objc_retain", .metric = {.budget = Budget::ceiling}, .value = &Counters::objc_retain},
    Published{.name = "objc_release", .metric = {.budget = Budget::ceiling}, .value = &Counters::objc_release},
    Published{.name = "objc_autorelease", .metric = {.budget = Budget::ceiling}, .value = &Counters::objc_autorelease},
    Published{.name = "objc_msg_send", .metric = {.budget = Budget::ceiling}, .value = &Counters::objc_msg_send},
    Published{.name = "peak_bytes", .metric = {.budget = Budget::ceiling, .unit = Unit::bytes}, .value = &Counters::peak_bytes, .per = nullptr},
    Published{.name = "footprint_bytes", .metric = {.budget = Budget::ceiling, .unit = Unit::bytes}, .value = &Counters::footprint_bytes, .per = nullptr}
};

struct Running {
    static inline constinit const Host* host{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [HEAP]

struct Heap_meter {
    std::reference_wrapper<const Heap_recorder> recorder;
    Heap_recording recording{};
    std::optional<double> opened{};
    double grown{uncounted};
    Counters counters{};

    explicit Heap_meter(const Heap_recorder& held)
        : recorder{held} {
        held.clear();
    }

    Heap_meter(Heap_meter&&) = delete;
    auto operator=(Heap_meter&&) -> Heap_meter& = delete;

    ~Heap_meter() { pause(); }

    auto resume() noexcept -> void {
        opened = reset_footprint() ? footprint_bytes() : uncounted;
        recorder.get().start();
    }

    auto pause() noexcept -> void {
        std::ranges::for_each(std::exchange(opened, std::nullopt), [this](double start) noexcept {
            recording = recorder.get().stop();
            grown = std::fmax(grown, footprint_bytes() - start);
            counters = recording.counters;
            counters.footprint_bytes = grown;
        });
    }

    auto note(const benchmark::State& state) const -> std::expected<Note, std::string> {
        const auto sites = [&] {
            return recording.sites | std::views::filter([](const Allocation_site& site) static {
                return site.count != 0U;
            }) | std::views::transform([iterations = static_cast<double>(state.iterations())](const Allocation_site& site) -> Call_site {
                const cpptrace::raw_trace trace{
                    .frames = site.stack | std::views::take_while([](const void* address) static { return address != nullptr; }) | std::views::transform([](const void* address) static {
                        return std::bit_cast<cpptrace::frame_ptr>(address) - 1U;
                    }) | std::ranges::to<std::vector>()
                };
                return {
                    .stack = trace.resolve().frames
                             | std::views::transform(&cpptrace::stacktrace_frame::symbol)
                             | std::views::drop_while([](const std::string& symbol) static { return symbol.starts_with("operator new"); })
                             | std::views::transform(cpptrace::prune_symbol)
                             | std::ranges::to<std::vector>(),
                    .allocations = static_cast<double>(site.count) / iterations,
                    .bytes = static_cast<double>(site.bytes) / iterations
                };
            }) | std::ranges::to<std::vector>();
        };
        return recording.unsized == 0U ? std::expected<Note, std::string>{Note{.sites = sites()}}
                                       : std::unexpected{std::format("the allocator hid the size of the blocks in {} heap events", recording.unsized)};
    }
};

// --- [THREADS]

struct Thread_meter {
    std::function<Counters()> sample{Running::host->thread_counters()};
    std::string_view thermal_state{Running::host->thermal_state()};
    Counters overhead{std::ranges::fold_left(
        std::views::indices(65), Counters{}, [this](const Counters& held, int) { return held.merged(spent(sample()), [](double least, double read) static { return std::fmin(least, read); }); })};
    Counters counters{overhead.merged(overhead, std::minus{})};
    Counters began{};

    auto spent(const Counters& start) const -> Counters {
        return start.merged(sample(), [](double before, double after) static { return after >= before ? after - before : uncounted; });
    }

    auto resume() -> void { began = sample(); }

    auto pause() -> void { counters = counters.merged(spent(began).merged(overhead, std::minus{}), std::plus{}); }

    auto note(const benchmark::State& state) const -> std::expected<Note, std::string> {
        const std::array defects{
            std::pair{state.threads() == 1 && counters.cycles > 100'000.0 && counters.performance_cycles < 0.98 * counters.cycles, std::string_view{"efficiency_core"}},
            std::pair{
                std::ranges::any_of(published, [this](const Published& row) { return std::isfinite(overhead.*row.value) && !std::isfinite(counters.*row.value); }),
                std::string_view{"host_stopped_counting"}
            },
            std::pair{Running::host->thermal_state() != thermal_state, std::string_view{"thermal_change"}}
        };
        return Note{.defects = defects | std::views::filter(&std::pair<bool, std::string_view>::first) | std::views::values | std::ranges::to<std::vector>()};
    }
};

// --- [RUNNING]

auto contain(std::invocable auto operation, const std::function<void(std::string_view)>& report) -> int try { return std::invoke(operation); } catch (const std::exception& error) {
    report(error.what());
    return EXIT_FAILURE;
}

}

// --- [MEASUREMENT]

struct Measurement::Meter {
    std::optional<std::variant<Thread_meter, Heap_meter>> held;

    explicit Meter(const benchmark::State& state)
        : held{
              !Running::host->recorder    ? decltype(held){std::in_place}
              : state.thread_index() == 0 ? decltype(held){std::in_place, std::in_place_type<Heap_meter>, *Running::host->recorder}
                                          : decltype(held){}
          } {}
};

Measurement::Measurement(benchmark::State& state)
    : state_{state}, meter_{std::make_unique<Meter>(state)} {}

Measurement::~Measurement() = default;

auto Measurement::capture_directory() noexcept -> const std::optional<std::filesystem::path>& { return Running::host->capture_directory; }

auto Measurement::resume() -> void {
    std::ranges::for_each(meter_->held, [](auto& held) static { held.visit([](auto& meter) static { meter.resume(); }); });
}

auto Measurement::pause() -> void {
    std::ranges::for_each(meter_->held, [](auto& held) static { held.visit([](auto& meter) static { meter.pause(); }); });
}

auto Measurement::publish() -> void {
    pause();
    const auto counted = [this](const auto& meter) {
        const auto counter_of = [this, &total = meter.counters](const Published& row) {
            const auto value = total.*row.value / (row.per != nullptr ? row.per(total, static_cast<double>(state_.iterations())) : 1.0);
            const auto flags = row.per == nullptr ? benchmark::Counter::kDefaults : benchmark::Counter::kAvgThreads;
            return std::isfinite(value) ? std::optional{std::pair{std::string{row.name}, benchmark::Counter{value, flags}}} : std::nullopt;
        };
        const auto publish = [&](const Note& note) {
            state_.counters.insert_range(published | std::views::transform(counter_of) | std::views::join | std::views::as_rvalue);
            state_.counters["invalid"] = note.defects.empty() ? 0.0 : 1.0;
            const auto label = note.defects.empty() && note.sites.empty() ? std::nullopt : std::optional{glz::ex::write_json(note)};
            std::ranges::for_each(label, [this](const std::string& text) { state_.SetLabel(text); });
        };
        const auto note = meter.note(state_);
        note ? publish(*note) : state_.SkipWithError(note.error());
    };
    std::ranges::for_each(meter_->held, [&counted](const auto& held) { held.visit(counted); });
}

// --- [CACHES]

Cache_eviction::Cache_eviction(std::optional<std::size_t> bytes)
    : bytes_(bytes ? *bytes : std::ranges::fold_left(benchmark::CPUInfo::Get().caches, 128UZ << 20U, [](std::size_t held, const benchmark::CPUInfo::CacheInfo& cache) static {
          return std::max(held, 2UZ * static_cast<std::size_t>(std::max(cache.size, 0)));
      })) {}

auto Cache_eviction::operator()() noexcept -> void {
    std::ranges::for_each(bytes_ | std::views::stride(static_cast<std::ptrdiff_t>(std::hardware_constructive_interference_size)), [](std::byte& line) static noexcept { line = ~line; });
    benchmark::DoNotOptimize(bytes_.data());
    benchmark::ClobberMemory();
}

// --- [RESULTS]

auto digest(std::span<const std::byte> bytes) noexcept -> std::uint64_t { return XXH3_64bits(bytes.data(), bytes.size()); }

auto verify(benchmark::State& state, bool holds, std::string_view failure) -> void {
    const auto skip = [](benchmark::State& measured, std::string_view reason) static { measured.SkipWithError(std::string{reason}); };
    const auto report = holds ? +[](benchmark::State&, std::string_view) static {} : +skip;
    report(state, failure);
}

auto describe(std::string_view owner, const std::map<std::string_view, Metric>& metrics) -> void { benchmark::AddCustomContext(std::format("metrics/{}", owner), glz::ex::write_json(metrics)); }

// --- [RUNNING]

auto run(std::span<char*> arguments, const Host& host, const std::function<void(std::string_view)>& report) -> int {
    return contain(
        [&] {
            auto count = static_cast<int>(arguments.size());
            benchmark::MaybeReenterWithoutASLR(count, arguments.data());
            benchmark::Initialize(&count, arguments.data());
            const auto benchmarked = [&] {
                Running::host = &host;
                auto metrics = published | std::views::transform([](const Published& row) static { return std::pair{row.name, row.metric}; }) | std::ranges::to<std::map>();
                metrics.insert({{"digest", {.sampling = Sampling::context}}, {"invalid", {.sampling = Sampling::context}}, {"wall_ns", {.unit = Unit::nanoseconds}}});
                describe("measurement", metrics);
                benchmark::AddCustomContext("compiler", __VERSION__);
                benchmark::AddCustomContext("counting", host.recorder ? "true" : "false");
                host.describe();
                register_benchmarks();
                const bool ran = benchmark::RunSpecifiedBenchmarks() > 0U;
                benchmark::Shutdown();
                return ran;
            };
            return !benchmark::ReportUnrecognizedArguments(count, arguments.data()) && benchmarked() ? EXIT_SUCCESS : EXIT_FAILURE;
        },
        report);
}

}
