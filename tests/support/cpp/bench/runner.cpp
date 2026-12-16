#include "bench/runner.hpp"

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
#include <format>
#include <functional>
#include <limits>
#include <map>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "bench/host.hpp"
#include "bench/ledger.h"
#include "bench/metric.hpp"
#include "bench/oracle.hpp"

namespace bench {
namespace {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Defect : std::uint8_t { efficiency_core, host_stopped_counting, thermal_change };

// --- [MODELS] --------------------------------------------------------------------------

struct Call_site {
    std::vector<std::string> stack;
    double allocations;
    double bytes;
};

struct Note {
    std::vector<Defect> defects;
    std::vector<Call_site> sites;
    std::vector<std::string> counts;
};

}
}

// --- [CODECS] --------------------------------------------------------------------------

template <>
struct glz::meta<bench::Budget> {
    using enum bench::Budget;
    static constexpr auto value = enumerate("latency", latency, "ceiling", ceiling, "zero-tolerance", zero_tolerance, "instructions", instructions);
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
    static constexpr auto value = enumerate("ns", nanoseconds, "nJ", nanojoules, "bytes", bytes, "MPix/s", megapixels_per_second);
};

template <>
struct glz::meta<bench::Metric> {
    static constexpr auto value = object(&bench::Metric::budget, &bench::Metric::polarity, &bench::Metric::sampling, &bench::Metric::unit);
};

template <>
struct glz::meta<bench::Defect> {
    using enum bench::Defect;
    static constexpr auto value = enumerate(efficiency_core, host_stopped_counting, thermal_change);
};

namespace bench {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

#if defined(__APPLE__) && defined(__aarch64__)
constexpr std::size_t cache_line_bytes = 128U;
#else
constexpr std::size_t cache_line_bytes = 64U;
#endif
constexpr std::size_t words_per_line = cache_line_bytes / sizeof(std::uint64_t);
constexpr std::size_t unreported_cache_floor_bytes = std::size_t{128U} << 20U;

// --- [MODELS] --------------------------------------------------------------------------

struct Meter {
    std::function<Reading()> start;
    std::function<Reading()> stop;
};

struct Tracked {
    Count count;
    std::uint64_t began{};
    std::uint64_t total{};
};

struct Defect_check {
    bool triggered;
    Defect defect;
};

struct Published {
    Metric metric;
    Quantity value;
    std::optional<Quantity> per{Quantity::iterations};
};

constexpr std::array published{
    Published{.metric = {.name = "instructions", .budget = Budget::instructions}, .value = Quantity::instructions},
    Published{.metric = {.name = "cycles"}, .value = Quantity::cycles},
    Published{.metric = {.name = "energy_nj", .unit = Unit::nanojoules}, .value = Quantity::energy_nj},
    Published{.metric = {.name = "ipc", .polarity = Polarity::higher, .sampling = Sampling::context}, .value = Quantity::instructions, .per = Quantity::cycles},
    Published{.metric = {.name = "p_ipc", .polarity = Polarity::higher, .sampling = Sampling::context}, .value = Quantity::performance_instructions, .per = Quantity::performance_cycles},
    Published{.metric = {.name = "p_core_ratio", .polarity = Polarity::higher, .sampling = Sampling::context}, .value = Quantity::performance_cycles, .per = Quantity::cycles},
    Published{.metric = {.name = "branch_misses", .budget = Budget::ceiling}, .value = Quantity::branch_misses},
    Published{.metric = {.name = "cache_misses", .budget = Budget::ceiling}, .value = Quantity::cache_misses},
    Published{.metric = {.name = "alloc_count", .budget = Budget::zero_tolerance}, .value = Quantity::alloc_count},
    Published{.metric = {.name = "alloc_bytes", .budget = Budget::ceiling, .unit = Unit::bytes}, .value = Quantity::alloc_bytes},
    Published{.metric = {.name = "live_bytes", .budget = Budget::zero_tolerance, .unit = Unit::bytes}, .value = Quantity::live_bytes},
    Published{.metric = {.name = "lock_contention", .budget = Budget::ceiling}, .value = Quantity::lock_contention},
    Published{.metric = {.name = "objc_retain", .budget = Budget::ceiling}, .value = Quantity::objc_retain},
    Published{.metric = {.name = "objc_release", .budget = Budget::ceiling}, .value = Quantity::objc_release},
    Published{.metric = {.name = "objc_autorelease", .budget = Budget::ceiling}, .value = Quantity::objc_autorelease},
    Published{.metric = {.name = "objc_msg_send", .budget = Budget::ceiling}, .value = Quantity::objc_msg_send},
    Published{.metric = {.name = "peak_bytes", .budget = Budget::ceiling, .unit = Unit::bytes}, .value = Quantity::peak_bytes, .per = std::nullopt},
    Published{.metric = {.name = "footprint_bytes", .budget = Budget::ceiling, .unit = Unit::bytes}, .value = Quantity::footprint_bytes, .per = std::nullopt},
    Published{.metric = {.name = "resident_peak_bytes", .sampling = Sampling::context, .unit = Unit::bytes}, .value = Quantity::resident_peak_bytes, .per = std::nullopt}
};

constexpr std::array beside{Metric{.name = "invalid", .sampling = Sampling::context}, Metric{.name = "oracle", .sampling = Sampling::context}, Metric{.name = "wall_ns", .unit = Unit::nanoseconds}};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto no_op() noexcept -> void {}

auto clear_ledger() noexcept -> void { bench_ledger_clear(); }

auto stop_ledger() noexcept -> void { bench_ledger_stop(); }

auto eviction_bytes() -> std::size_t {
    return std::ranges::fold_left(benchmark::CPUInfo::Get().caches, unreported_cache_floor_bytes, [](std::size_t held, const benchmark::CPUInfo::CacheInfo& cache) {
        return std::ranges::max(held, 2U * static_cast<std::size_t>(std::ranges::max(cache.size, 0)));
    });
}

auto ledger_reading() noexcept -> Reading {
    const auto ledger = bench_ledger_read();
    return footprint()
        .with(Quantity::alloc_count, ledger.alloc_count)
        .with(Quantity::alloc_bytes, ledger.alloc_bytes)
        .with(Quantity::live_bytes, ledger.live_bytes)
        .with(Quantity::peak_bytes, ledger.peak_bytes)
        .with(Quantity::lock_contention, ledger.lock_contention)
        .with(Quantity::objc_retain, ledger.objc_retain)
        .with(Quantity::objc_release, ledger.objc_release)
        .with(Quantity::objc_autorelease, ledger.objc_autorelease)
        .with(Quantity::objc_msg_send, ledger.objc_msg_send);
}

auto meter_for(bool skipped, bool counting) -> Meter {
    const auto ledger = [] static -> Meter {
        bench_ledger_clear();
        return {
            .start =
                [] static {
                    const auto reset = reset_footprint();
                    const auto reading = ledger_reading();
                    bench_ledger_start();
                    return reset ? reading : reading.with(Quantity::footprint_bytes, std::numeric_limits<double>::quiet_NaN());
                },
            .stop =
                [] static {
                    bench_ledger_stop();
                    return ledger_reading();
                }
        };
    };
    const auto single = [](std::function<Reading()> read) static -> Meter { return {.start = read, .stop = read}; };
    return counting ? ledger() : skipped || bench_ledger_hooked() ? single([] static { return Reading{}; }) : single(thread_meter());
}

auto call_sites(double iterations) -> std::vector<Call_site> {
    const auto resolved = [iterations](const bench_site& site) {
        const cpptrace::raw_trace trace{site.stack | std::views::take_while([](const void* address) static { return address != nullptr; }) | std::views::transform([](const void* address) static {
            return std::bit_cast<cpptrace::frame_ptr>(address) - 1U;
        }) | std::ranges::to<std::vector>()};
        return Call_site{
            .stack = trace.resolve().frames
                     | std::views::transform(&cpptrace::stacktrace_frame::symbol)
                     | std::views::drop_while([](const std::string& symbol) static { return symbol.starts_with("operator new"); })
                     | std::views::transform(cpptrace::prune_symbol)
                     | std::ranges::to<std::vector<std::string>>(),
            .allocations = static_cast<double>(site.count) / iterations,
            .bytes = static_cast<double>(site.bytes) / iterations
        };
    };
    auto sites = std::views::indices(bench_site_capacity + 1UZ)
                 | std::views::transform(bench_ledger_site)
                 | std::views::filter([](const bench_site& site) static { return site.count > 0U; })
                 | std::views::transform(resolved)
                 | std::ranges::to<std::vector>();
    std::ranges::sort(sites, std::ranges::greater{}, &Call_site::bytes);
    return sites;
}

template <std::invocable Work, std::invocable<std::string_view> Failure>
auto boundary(Work work, Failure fail) noexcept -> int try {
    return std::invoke(work);
} catch (const std::exception& error) {
    return fail(error.what());
} catch (...) {
    return fail("benchmark: unknown exception");
}

auto counting_environment() -> std::string {
    constexpr std::string_view value{BENCH_COUNTING_VALUE};
    return glz::ex::write_json(value.empty() ? std::map<std::string_view, std::string_view>{} : std::map<std::string_view, std::string_view>{{BENCH_COUNTING_VARIABLE, value}});
}

}

// --- [SERVICES] ------------------------------------------------------------------------

Cache_evictor::Cache_evictor()
    : Cache_evictor{eviction_bytes()} {}

Cache_evictor::Cache_evictor(std::size_t bytes)
    : words_(((bytes + cache_line_bytes - 1U) / cache_line_bytes) * words_per_line) {}

auto Cache_evictor::evict() noexcept -> void {
    std::ranges::for_each(std::views::indices(words_.size() / words_per_line), [this](std::size_t line) noexcept { ++words_[line * words_per_line]; });
    benchmark::ClobberMemory();
}

struct Measurement::Session {
    Meter meter;
    std::vector<Tracked> counts;
    Reading overhead;
    Reading began;
    Reading total;
    std::optional<Thermal> thermal;
    bool counting;
    bool running{false};
};

Measurement::Measurement(benchmark::State& state, std::vector<Count> counts)
    : state_{state}, session_{[&] {
          const bool counting = !state.skipped() && bench_ledger_hooked() && state.thread_index() == 0;
          auto active = counting ? std::move(counts) : std::vector<Count>{};
          return std::make_unique<Session>(Session{
              .meter = meter_for(state.skipped(), counting),
              .counts = active | std::views::transform([](Count& item) static { return Tracked{.count = std::move(item)}; }) | std::ranges::to<std::vector>(),
              .overhead = Reading::none(),
              .began = {},
              .total = Reading::none(),
              .thermal = state.skipped() ? std::nullopt : thermal_state(),
              .counting = counting
          });
      }()} {
    resume();
    pause();
    session_->overhead = std::exchange(session_->total, Reading::none()).with(Quantity::iterations, 0.0);
    (session_->counting ? &clear_ledger : &no_op)();
    resume();
}

Measurement::~Measurement() { (session_->counting && session_->running ? &stop_ledger : &no_op)(); }

auto Measurement::resume() -> void {
    std::ranges::for_each(session_->counts, [](Tracked& row) static { row.began = row.count.read(); });
    session_->began = session_->meter.start().with(Quantity::iterations, static_cast<double>(state_.iterations()));
    session_->running = true;
}

auto Measurement::pause() -> void {
    session_->running = false;
    const auto ended = session_->meter.stop().with(Quantity::iterations, static_cast<double>(state_.iterations()));
    std::ranges::for_each(session_->counts, [](Tracked& row) static { row.total += row.count.read() - row.began; });
    session_->total = session_->total.after(session_->began, ended.with(Quantity::footprint_bytes, ended[Quantity::footprint_bytes] - session_->began[Quantity::footprint_bytes]), session_->overhead);
}

auto Measurement::publish() -> void {
    constexpr double settled_cycles = 100'000.0;
    constexpr double minimum_performance_share = 0.98;
    pause();
    const auto ratio = [](double numerator, double denominator) static noexcept { return denominator != 0.0 ? numerator / denominator : std::numeric_limits<double>::quiet_NaN(); };
    const double iterations = session_->total[Quantity::iterations];
    const auto value_of = [this, ratio](const Published& row) { return ratio(session_->total[row.value], row.per.transform([this](Quantity per) { return session_->total[per]; }).value_or(1.0)); };
    std::ranges::for_each(published | std::views::filter([&](const Published& row) { return std::isfinite(value_of(row)); }),
        [&](const Published& row) { state_.counters[std::string{row.metric.name}] = benchmark::Counter{value_of(row), row.per ? benchmark::Counter::kAvgThreads : benchmark::Counter::kDefaults}; });
    const auto per_iteration = [iterations, ratio](const Tracked& row) { return ratio(static_cast<double>(row.total), iterations); };
    std::ranges::for_each(session_->counts | std::views::filter([&](const Tracked& row) { return std::isfinite(per_iteration(row)); }),
        [&](const Tracked& row) { state_.counters[row.count.name] = benchmark::Counter{per_iteration(row), benchmark::Counter::kDefaults}; });
    const std::array defects{
        Defect_check{
            .triggered = state_.threads() == 1 && session_->total[Quantity::cycles] > settled_cycles
                         && session_->total[Quantity::performance_cycles] < minimum_performance_share * session_->total[Quantity::cycles],
            .defect = Defect::efficiency_core
        },
        Defect_check{.triggered = std::isfinite(session_->began[Quantity::cycles]) && !std::isfinite(session_->total[Quantity::cycles]), .defect = Defect::host_stopped_counting},
        Defect_check{.triggered = !session_->counting && !state_.skipped() && thermal_state() != session_->thermal, .defect = Defect::thermal_change}
    };
    const double samples = iterations * state_.threads();
    const Note note{
        .defects = defects | std::views::filter(&Defect_check::triggered) | std::views::transform(&Defect_check::defect) | std::ranges::to<std::vector>(),
        .sites = session_->counting && samples > 0.0 ? call_sites(samples) : std::vector<Call_site>{},
        .counts = session_->counts | std::views::transform([](const Tracked& row) static { return row.count.name; }) | std::ranges::to<std::vector>()
    };
    state_.counters["invalid"] = note.defects.empty() ? 0.0 : 1.0;
    const auto label = !note.defects.empty() || !note.sites.empty() || !note.counts.empty() ? std::optional{glz::ex::write_json(note)} : std::nullopt;
    std::ranges::for_each(label, [this](const std::string& value) { state_.SetLabel(value); });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto digest(std::span<const std::byte> bytes) noexcept -> std::uint64_t { return XXH3_64bits(bytes.data(), bytes.size()); }

auto verify_oracle(benchmark::State& state, bool holds, std::string_view message) -> void {
    const auto failure = holds || state.skipped() ? std::nullopt : std::make_optional<std::string>(message);
    std::ranges::for_each(failure, [&state](const std::string& reason) { state.SkipWithError(reason); });
}

auto describe(std::string_view owner, std::span<const Metric> metrics) -> void {
    std::map<std::string_view, Metric> named{};
    std::ranges::for_each(metrics, [&named](const Metric& metric) { named.emplace(metric.name, metric); });
    benchmark::AddCustomContext(std::format("metrics/{}", owner), glz::ex::write_json(named));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto run(std::span<char*> arguments, const std::function<void(std::string_view)>& report) noexcept -> int {
    return boundary(
        [arguments] {
            auto count = static_cast<int>(arguments.size());
            benchmark::MaybeReenterWithoutASLR(count, arguments.data());
            benchmark::AddCustomContext("counting_environment", counting_environment());
            benchmark::AddCustomContext("counting", bench_ledger_hooked() ? "true" : "false");
            prepare_host();
            describe("measurement", std::views::concat(published | std::views::transform(&Published::metric), beside) | std::ranges::to<std::vector>());
            benchmark::AddCustomContext("compiler", __VERSION__);
            register_benchmarks();
            benchmark::Initialize(&count, arguments.data());
            const bool accepted = !benchmark::ReportUnrecognizedArguments(count, arguments.data()) && benchmark::RunSpecifiedBenchmarks() > 0U;
            benchmark::Shutdown();
            return accepted ? EXIT_SUCCESS : EXIT_FAILURE;
        },
        [&report](std::string_view message) noexcept {
            return boundary(
                [&] {
                    report(message);
                    return EXIT_FAILURE;
                },
                [](std::string_view) static noexcept { return EXIT_FAILURE; });
        });
}

}
