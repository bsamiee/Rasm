#include "runner.hpp"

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
#include <magic_enum/magic_enum.hpp>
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
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "counters.hpp"
#include "heap.hpp"
#include "host.hpp"
#include "metric.hpp"
#include "results.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Enum>
    requires std::is_enum_v<Enum>
struct glz::meta<Enum> {
    static constexpr auto keys = magic_enum::enum_names<Enum>();
    static constexpr auto value = magic_enum::enum_values<Enum>();
};

template <>
struct glz::meta<bench::Budget> {
    using enum bench::Budget;
    static constexpr auto value = enumerate("latency", latency, "ceiling", ceiling, "zero-tolerance", zero_tolerance, "instructions", instructions);
};

template <>
struct glz::meta<bench::Unit> {
    using enum bench::Unit;
    static constexpr auto value = enumerate("ns", nanoseconds, "nJ", nanojoules, "bytes", bytes, "MPix/s", megapixels_per_second);
};

namespace bench {

struct Call_site {
    std::vector<std::string> stack;
    double allocations;
    double bytes;
};

struct Note {
    std::vector<std::string_view> defects{};
    std::vector<Call_site> sites{};
};

struct Published {
    std::string_view name;
    Metric metric;
    double Counters::* value;
    double Counters::* per{&Counters::iterations};
};

namespace {

constexpr std::array published{
    Published{.name = "instructions", .metric = {.budget = Budget::instructions}, .value = &Counters::instructions},
    Published{.name = "cycles", .metric = {}, .value = &Counters::cycles},
    Published{.name = "energy_nj", .metric = {.unit = Unit::nanojoules}, .value = &Counters::energy_nj},
    Published{.name = "ipc", .metric = {.polarity = Polarity::higher, .sampling = Sampling::context}, .value = &Counters::instructions, .per = &Counters::cycles},
    Published{.name = "p_ipc", .metric = {.polarity = Polarity::higher, .sampling = Sampling::context}, .value = &Counters::performance_instructions, .per = &Counters::performance_cycles},
    Published{.name = "p_core_ratio", .metric = {.polarity = Polarity::higher, .sampling = Sampling::context}, .value = &Counters::performance_cycles, .per = &Counters::cycles},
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
    Published{.name = "footprint_bytes", .metric = {.budget = Budget::ceiling, .unit = Unit::bytes}, .value = &Counters::footprint_bytes, .per = nullptr},
    Published{.name = "resident_peak_bytes", .metric = {.sampling = Sampling::context, .unit = Unit::bytes}, .value = &Counters::resident_peak_bytes, .per = nullptr}
};

struct Running {
    static inline constinit const Host* host{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto change = [](double before, double after) static { return after >= before ? after - before : uncounted; };

constexpr auto greatest = [](double held, double read) static { return std::fmax(held, read); };

constexpr auto least = [](double held, double read) static { return std::fmin(held, read); };

// --- [HEAP]

auto call_site(const Allocation_site& site, double iterations) -> Call_site {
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
}

class Heap_meter {
public:
    explicit Heap_meter(const Heap_recorder& recorder)
        : recorder_{recorder} {
        recorder.clear();
    }

    auto resume() -> void {
        memory_ = memory_.merged({.resident_peak_bytes = process_memory().resident_peak_bytes}, greatest);
        footprint_ = reset_footprint() ? process_memory().footprint_bytes : uncounted;
        recorder_.get().start();
    }

    auto pause() -> void {
        recording_ = recorder_.get().stop();
        const auto held = process_memory();
        memory_ = memory_.merged({.footprint_bytes = held.footprint_bytes - footprint_, .resident_peak_bytes = held.resident_peak_bytes}, greatest);
    }

    auto total() const -> Counters { return recording_.counters.merged(memory_, greatest); }

    auto note(const benchmark::State& state) const -> std::expected<Note, std::string> {
        const auto sites = [&] {
            return recording_.sites | std::views::filter([](const Allocation_site& site) static { return site.count != 0U; }) | std::views::transform([&](const Allocation_site& site) {
                return call_site(site, static_cast<double>(state.iterations()));
            }) | std::ranges::to<std::vector>();
        };
        return recording_.unsized == 0U ? std::expected<Note, std::string>{Note{.sites = sites()}}
                                        : std::unexpected{std::format("the allocator hid the size of the blocks in {} heap events", recording_.unsized)};
    }

private:
    std::reference_wrapper<const Heap_recorder> recorder_;
    Heap_recording recording_{};
    Counters memory_{};
    double footprint_{uncounted};
};

// --- [THREADS]

class Thread_meter {
public:
    auto resume() -> void { began_ = sample_(); }

    auto pause() -> void { total_ = total_.merged(spent(began_).merged(overhead_, std::minus{}), std::plus{}); }

    auto total() const -> Counters { return total_; }

    auto note(const benchmark::State& state) const -> std::expected<Note, std::string> {
        constexpr double settled_cycles = 100'000.0;
        constexpr double least_performance_share = 0.98;
        const std::array defects{
            std::pair{state.threads() == 1 && total_.cycles > settled_cycles && total_.performance_cycles < least_performance_share * total_.cycles, std::string_view{"efficiency_core"}},
            std::pair{
                std::ranges::any_of(published, [this](const Published& row) { return std::isfinite(overhead_.*row.value) && !std::isfinite(total_.*row.value); }),
                std::string_view{"host_stopped_counting"}
            },
            std::pair{Running::host->thermal_state() != thermal_state_, std::string_view{"thermal_change"}}
        };
        return Note{.defects = defects | std::views::filter(&std::pair<bool, std::string_view>::first) | std::views::values | std::ranges::to<std::vector>()};
    }

private:
    auto spent(const Counters& began) const -> Counters { return began.merged(sample_(), change); }

    std::function<Counters()> sample_{thread_counters()};
    std::string_view thermal_state_{Running::host->thermal_state()};
    Counters overhead_{std::ranges::fold_left(std::views::indices(64), Counters{}, [this](const Counters& held, int) { return held.merged(spent(sample_()), least); })};
    Counters total_{overhead_.merged(overhead_, std::minus{})};
    Counters began_{};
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

    static auto of(const benchmark::State& state) -> Meter {
        const auto recorder = heap_recorder();
        return !recorder ? Meter{.held{std::in_place}} : state.thread_index() == 0 ? Meter{.held{std::in_place, std::in_place_type<Heap_meter>, *recorder}} : Meter{};
    }
};

Measurement::Measurement(benchmark::State& state)
    : state_{state}, meter_{std::make_unique<Meter>(Meter::of(state))} {}

Measurement::~Measurement() = default;

auto Measurement::resume() -> void {
    std::ranges::for_each(meter_->held, [](auto& held) static { held.visit([](auto& meter) static { meter.resume(); }); });
}

auto Measurement::pause() -> void {
    std::ranges::for_each(meter_->held, [](auto& held) static { held.visit([](auto& meter) static { meter.pause(); }); });
}

auto Measurement::publish() -> void {
    pause();
    std::ranges::for_each(meter_->held, [this](const auto& held) {
        held.visit([this](const auto& meter) {
            const auto counter_of = [this, total = meter.total()](const Published& row) {
                const double per = row.per == nullptr ? 1.0 : row.per == &Counters::iterations ? static_cast<double>(state_.iterations()) : total.*row.per;
                return std::pair{std::string{row.name}, benchmark::Counter{total.*row.value / per, row.per == nullptr ? benchmark::Counter::kDefaults : benchmark::Counter::kAvgThreads}};
            };
            const auto publish = [&](const Note& note) {
                state_.counters.insert_range(published | std::views::transform(counter_of) | std::views::filter([](const auto& counter) static { return std::isfinite(counter.second.value); }));
                state_.counters["invalid"] = note.defects.empty() ? 0.0 : 1.0;
                const auto label = note.defects.empty() && note.sites.empty() ? std::nullopt : std::optional{glz::ex::write_json(note)};
                std::ranges::for_each(label, [this](const std::string& text) { state_.SetLabel(text); });
            };
            const auto note = meter.note(state_);
            note ? publish(*note) : state_.SkipWithError(note.error());
        });
    });
}

// --- [CACHES]

Cache_eviction::Cache_eviction()
    : Cache_eviction{std::ranges::fold_left(benchmark::CPUInfo::Get().caches, std::size_t{128U} << 20U, [](std::size_t held, const benchmark::CPUInfo::CacheInfo& cache) static {
          return std::max(held, 2U * static_cast<std::size_t>(std::max(cache.size, 0)));
      })} {}

Cache_eviction::Cache_eviction(std::size_t bytes)
    : bytes_(bytes) {}

auto Cache_eviction::operator()() noexcept -> void {
    std::ranges::for_each(bytes_ | std::views::stride(static_cast<std::ptrdiff_t>(std::hardware_constructive_interference_size)), [](std::byte& line) static noexcept { line = ~line; });
    benchmark::ClobberMemory();
}

// --- [RESULTS]

auto digest(std::span<const std::byte> bytes) noexcept -> std::uint64_t { return XXH3_64bits(bytes.data(), bytes.size()); }

auto verify(benchmark::State& state, bool holds, std::string_view failure) -> void {
    const auto refused = holds ? std::nullopt : std::optional<std::string>{failure};
    std::ranges::for_each(refused, [&state](const std::string& reason) { state.SkipWithError(reason); });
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
                benchmark::AddCustomContext("counting", heap_recorder() ? "true" : "false");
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
