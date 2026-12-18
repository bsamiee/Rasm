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
#include <stdexcept>
#include <string>
#include <string_view>
#include <tuple>
#include <utility>
#include <variant>
#include <vector>

#include "bench/host.hpp"
#include "bench/ledger.h"
#include "bench/metric.hpp"
#include "bench/oracle.hpp"

namespace bench {

namespace {

enum class Defect : std::uint8_t { efficiency_core, host_stopped_counting, thermal_change };

struct Call_site {
    std::vector<std::string> stack;
    double allocations;
    double bytes;
};

struct Note {
    std::vector<Defect> defects;
    std::vector<Call_site> sites;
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

auto call_sites(double iterations) -> std::vector<Call_site> {
    const auto copy_sites = [](bench_site* output, std::size_t capacity) static {
        const auto [required, recording] = bench_ledger_copy_sites(output, capacity);
        if (recording) {
            throw std::logic_error("Allocation call sites require stopped counting");
        }
        return required;
    };
    std::unique_ptr<bench_site[]> storage;
    std::size_t capacity{};
    auto required = copy_sites(nullptr, capacity);
    while (required > capacity) {
        capacity = capacity == 0U ? required : std::size_t{bench_site_capacity};
        storage = std::make_unique_for_overwrite<bench_site[]>(capacity);
        required = copy_sites(storage.get(), capacity);
    }
    if (required == 0U) {
        return {};
    }
    const std::span sites{storage.get(), required};
    const auto addresses_of = [](const bench_site& site) static {
        return std::span{site.stack} | std::views::take_while([](const void* address) static { return address != nullptr; }) | std::views::transform([](const void* address) static {
            return std::bit_cast<cpptrace::frame_ptr>(address) - 1U;
        });
    };
    auto addresses = sites | std::views::transform(addresses_of) | std::views::join | std::ranges::to<std::vector>();
    std::ranges::sort(addresses);
    const auto duplicates = std::ranges::unique(addresses);
    addresses.erase(duplicates.begin(), duplicates.end());
    const auto trace = cpptrace::raw_trace{.frames = std::move(addresses)}.resolve();
    auto frames = trace.frames | std::views::chunk_by([](const cpptrace::stacktrace_frame& frame, const cpptrace::stacktrace_frame&) static { return frame.is_inline; })
                  | std::ranges::to<std::vector>();
    const auto address_of = [](const auto& group) static { return group.back().raw_address; };
    std::ranges::sort(frames, {}, address_of);
    const auto symbols_at = [&](cpptrace::frame_ptr address) -> std::span<const cpptrace::stacktrace_frame> {
        const auto found = std::ranges::lower_bound(frames, address, {}, address_of);
        return found != frames.end() && address_of(*found) == address ? std::span{*found} : std::span<const cpptrace::stacktrace_frame>{};
    };
    const auto resolved = [&](const bench_site& site) {
        return Call_site{
            .stack = addresses_of(site) | std::views::transform(symbols_at) | std::views::join | std::views::transform(&cpptrace::stacktrace_frame::symbol)
                     | std::views::drop_while([](const std::string& symbol) static { return symbol.starts_with("operator new"); })
                     | std::views::transform(cpptrace::prune_symbol)
                     | std::ranges::to<std::vector<std::string>>(),
            .allocations = static_cast<double>(site.count) / iterations,
            .bytes = static_cast<double>(site.bytes) / iterations
        };
    };
    auto resolved_sites = sites | std::views::transform(resolved) | std::ranges::to<std::vector>();
    std::ranges::sort(resolved_sites, std::ranges::greater{}, [](const Call_site& site) static { return std::tie(site.bytes, site.allocations, site.stack); });
    return resolved_sites;
}

auto report_failure(const std::function<void(std::string_view)>& report, std::string_view message) noexcept -> int try {
    report(message);
    return EXIT_FAILURE;
} catch (...) {
    return EXIT_FAILURE;
}

auto counting_environment() -> std::string {
    constexpr std::array stated{std::pair<std::string_view, std::string_view>{BENCH_COUNTING_VARIABLE, BENCH_COUNTING_VALUE}};
    return glz::ex::write_json(stated | std::views::filter([](const auto& row) static { return !row.second.empty(); }) | std::ranges::to<std::map>());
}

}

// --- [SERVICES] ------------------------------------------------------------------------

Cache_evictor::Cache_evictor()
    : Cache_evictor{eviction_bytes()} {}

Cache_evictor::Cache_evictor(std::size_t bytes)
    : words_((bytes / cache_line_bytes + (bytes % cache_line_bytes != 0U ? 1U : 0U)) * words_per_line) {}

auto Cache_evictor::evict() noexcept -> void {
    std::ranges::for_each(std::views::indices(words_.size() / words_per_line), [this](std::size_t line) noexcept { ++words_[line * words_per_line]; });
    benchmark::ClobberMemory();
}

struct Measurement::Session {
    struct Allocation {
        bool footprint_complete{true};

        static auto begin() noexcept -> Reading {
            const bool reset = reset_footprint();
            const auto baseline = ledger_reading();
            bench_ledger_start();
            return reset ? baseline : baseline.with(Quantity::footprint_bytes, std::numeric_limits<double>::quiet_NaN());
        }

        auto accumulate(const Reading& total, const Reading& began) noexcept -> Reading {
            bench_ledger_stop();
            const auto ended = ledger_reading();
            const auto growth = ended[Quantity::footprint_bytes] - began[Quantity::footprint_bytes];
            footprint_complete = footprint_complete && std::isfinite(growth);
            const auto next = total.after(began, ended.with(Quantity::footprint_bytes, growth), Reading::none());
            constexpr auto unavailable = std::numeric_limits<double>::quiet_NaN();
            return next.with(Quantity::footprint_bytes, footprint_complete ? next[Quantity::footprint_bytes] : unavailable)
                .with(Quantity::peak_bytes, std::isfinite(next[Quantity::live_bytes]) ? next[Quantity::peak_bytes] : unavailable);
        }
    };

    struct Hardware {
        std::function<Reading()> sample;
        Reading overhead;
        std::optional<Thermal> thermal;
        bool interrupted{false};

        auto begin() const -> Reading { return sample(); }

        auto accumulate(const Reading& total, const Reading& began) -> Reading {
            constexpr std::array counters{
                Quantity::instructions, Quantity::cycles, Quantity::performance_instructions, Quantity::performance_cycles,
                Quantity::energy_nj, Quantity::branch_misses, Quantity::cache_misses
            };
            const auto ended = sample();
            const auto next = total.after(began, ended, overhead);
            interrupted = interrupted || std::ranges::any_of(counters, [&](Quantity counter) {
                const bool present = std::isfinite(overhead[counter]) || std::isfinite(began[counter]) || std::isfinite(ended[counter]);
                return present && (!std::isfinite(next[counter]) || ended[counter] < began[counter]);
            });
            return next;
        }
    };

    std::variant<Allocation, Hardware> meter;
    std::optional<Reading> began{};
    Reading total{Reading::none()};
};

Measurement::Measurement(benchmark::State& state)
    : state_{state}, session_{[&] {
          if (state.skipped()) {
              return std::unique_ptr<Session>{};
          }
          if (bench_ledger_hooked()) {
              if (state.threads() != 1) {
                  state.SkipWithError("Process-wide allocation counting requires one benchmark worker");
                  return std::unique_ptr<Session>{};
              }
              bench_ledger_clear();
              return std::make_unique<Session>(Session{.meter = Session::Allocation{}});
          }
          auto sample = thread_meter();
          const auto began = sample();
          const auto overhead = Reading::none().after(began, sample(), Reading::none());
          return std::make_unique<Session>(Session{.meter = Session::Hardware{.sample = std::move(sample), .overhead = overhead, .thermal = thermal_state()}});
      }()} {}

Measurement::~Measurement() {
    if (session_ && session_->began && std::holds_alternative<Session::Allocation>(session_->meter)) {
        bench_ledger_stop();
    }
}

auto Measurement::resume() -> void {
    if (session_ && !session_->began && !state_.skipped()) {
        session_->began = std::visit([](const auto& meter) static { return meter.begin(); }, session_->meter);
    }
}

auto Measurement::pause() -> void {
    if (session_ && session_->began) {
        const auto began = *std::exchange(session_->began, std::nullopt);
        session_->total = std::visit([&](auto& meter) { return meter.accumulate(session_->total, began); }, session_->meter);
    }
}

auto Measurement::publish() -> void {
    pause();
    if (!session_ || state_.skipped() || state_.iterations() <= 0) {
        return;
    }
    constexpr double settled_cycles = 100'000.0;
    constexpr double minimum_performance_share = 0.98;
    const auto* const hardware = std::get_if<Session::Hardware>(&session_->meter);
    const double iterations = static_cast<double>(state_.iterations());
    const auto total = session_->total.with(Quantity::iterations, iterations);
    const auto publish = [&] {
        std::ranges::for_each(published, [&](const Published& row) {
            const double denominator = row.per.transform([&total](Quantity per) { return total[per]; }).value_or(1.0);
            const double value = denominator > 0.0 ? total[row.value] / denominator : std::numeric_limits<double>::quiet_NaN();
            if (std::isfinite(value)) {
                state_.counters[std::string{row.metric.name}] = benchmark::Counter{value, hardware && row.per ? benchmark::Counter::kAvgThreads : benchmark::Counter::kDefaults};
            }
        });
        const std::array defects{
            Defect_check{
                .triggered = state_.threads() == 1 && total[Quantity::cycles] > settled_cycles
                             && total[Quantity::performance_cycles] < minimum_performance_share * total[Quantity::cycles],
                .defect = Defect::efficiency_core
            },
            Defect_check{.triggered = hardware && hardware->interrupted, .defect = Defect::host_stopped_counting},
            Defect_check{.triggered = hardware && thermal_state() != hardware->thermal, .defect = Defect::thermal_change}
        };
        const Note note{
            .defects = defects | std::views::filter(&Defect_check::triggered) | std::views::transform(&Defect_check::defect) | std::ranges::to<std::vector>(),
            .sites = hardware == nullptr ? call_sites(iterations) : std::vector<Call_site>{}
        };
        state_.counters["invalid"] = note.defects.empty() ? 0.0 : 1.0;
        const auto label = !note.defects.empty() || !note.sites.empty() ? std::optional{glz::ex::write_json(note)} : std::nullopt;
        std::ranges::for_each(label, [this](const std::string& value) { state_.SetLabel(value); });
    };
    constexpr std::array required{Quantity::alloc_count, Quantity::alloc_bytes, Quantity::live_bytes};
    const auto missing = hardware != nullptr ? published.end() : std::ranges::find_if(published, [&](const Published& row) {
        return std::ranges::contains(required, row.value) && !std::isfinite(total[row.value]);
    });
    return missing == published.end()
               ? publish()
               : state_.SkipWithError(std::format("Allocation trace could not report {}. Check allocator logger ownership and whether the allocator exposes block sizes.", missing->metric.name));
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

auto run(std::span<char*> arguments, const std::function<void(std::string_view)>& report) noexcept -> int try {
    if (arguments.empty() || !std::in_range<int>(arguments.size()) || std::ranges::any_of(arguments, [](const char* value) static { return value == nullptr; })) {
        return report_failure(report, "benchmark requires a program name and a valid argument vector");
    }
    auto argv = arguments | std::ranges::to<std::vector>();
    argv.push_back(nullptr);
    auto count = static_cast<int>(arguments.size());
    benchmark::MaybeReenterWithoutASLR(count, argv.data());
    benchmark::Initialize(&count, argv.data());
    struct Shutdown {
        Shutdown() = default;
        Shutdown(const Shutdown&) = delete;
        auto operator=(const Shutdown&) -> Shutdown& = delete;
        ~Shutdown() { benchmark::Shutdown(); }
    };
    const Shutdown shutdown{};
    if (benchmark::ReportUnrecognizedArguments(count, argv.data())) {
        return EXIT_FAILURE;
    }
    benchmark::AddCustomContext("counting_environment", counting_environment());
    benchmark::AddCustomContext("counting", bench_ledger_hooked() ? "true" : "false");
    prepare_host();
    describe("measurement", std::views::concat(published | std::views::transform(&Published::metric), beside) | std::ranges::to<std::vector>());
    benchmark::AddCustomContext("compiler", __VERSION__);
    register_benchmarks();
    return benchmark::RunSpecifiedBenchmarks() > 0U ? EXIT_SUCCESS : EXIT_FAILURE;
} catch (const std::exception& error) {
    return report_failure(report, error.what());
} catch (...) {
    return report_failure(report, "benchmark: unknown exception");
}

}
