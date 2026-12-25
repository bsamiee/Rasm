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
#include <expected>
#include <filesystem>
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

// --- [VALUES] --------------------------------------------------------------------------

#if defined(__APPLE__) && defined(__aarch64__)
constexpr std::size_t cache_line_bytes = 128U;
#else
constexpr std::size_t cache_line_bytes = 64U;
#endif
constexpr std::size_t words_per_line = cache_line_bytes / sizeof(std::uint64_t);
constexpr std::size_t overhead_probes = 64U;
constexpr std::size_t unreported_cache_floor_bytes = std::size_t{128U} << 20U;

constexpr std::array beside{Metric{.name = "invalid", .sampling = Sampling::context}, Metric{.name = "oracle", .sampling = Sampling::context}, Metric{.name = "wall_ns", .unit = Unit::nanoseconds}};

// --- [TYPES] ---------------------------------------------------------------------------

enum class Defect : std::uint8_t { efficiency_core, host_stopped_counting, thermal_change };

class Hosting {
public:
    explicit Hosting(const Host& host) noexcept
        : previous_{std::exchange(active, &host)} {}

    Hosting(const Hosting&) = delete;
    auto operator=(const Hosting&) -> Hosting& = delete;

    ~Hosting() { active = previous_; }

    static auto thermal() -> std::optional<Thermal> { return active != nullptr && active->thermal ? active->thermal() : std::nullopt; }

private:
    static inline constinit const Host* active{};

    const Host* previous_;
};

struct Call_site {
    std::vector<std::string> stack;
    double allocations;
    double bytes;
};

struct Note {
    std::vector<Defect> defects;
    std::vector<Call_site> sites;
};

struct Defect_check {
    bool triggered;
    Defect defect;
};

struct Published {
    Metric metric;
    Quantity value;
    std::optional<Quantity> per{Quantity::iterations};
    bool allocation_required{false};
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
    Published{.metric = {.name = "alloc_count", .budget = Budget::zero_tolerance}, .value = Quantity::alloc_count, .allocation_required = true},
    Published{.metric = {.name = "alloc_bytes", .budget = Budget::ceiling, .unit = Unit::bytes}, .value = Quantity::alloc_bytes, .allocation_required = true},
    Published{.metric = {.name = "live_bytes", .budget = Budget::zero_tolerance, .unit = Unit::bytes}, .value = Quantity::live_bytes, .allocation_required = true},
    Published{.metric = {.name = "lock_contention", .budget = Budget::ceiling}, .value = Quantity::lock_contention},
    Published{.metric = {.name = "objc_retain", .budget = Budget::ceiling}, .value = Quantity::objc_retain},
    Published{.metric = {.name = "objc_release", .budget = Budget::ceiling}, .value = Quantity::objc_release},
    Published{.metric = {.name = "objc_autorelease", .budget = Budget::ceiling}, .value = Quantity::objc_autorelease},
    Published{.metric = {.name = "objc_msg_send", .budget = Budget::ceiling}, .value = Quantity::objc_msg_send},
    Published{.metric = {.name = "peak_bytes", .budget = Budget::ceiling, .unit = Unit::bytes}, .value = Quantity::peak_bytes, .per = std::nullopt},
    Published{.metric = {.name = "footprint_bytes", .budget = Budget::ceiling, .unit = Unit::bytes}, .value = Quantity::footprint_bytes, .per = std::nullopt},
    Published{.metric = {.name = "resident_peak_bytes", .sampling = Sampling::context, .unit = Unit::bytes}, .value = Quantity::resident_peak_bytes, .per = std::nullopt}
};

}
}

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
struct glz::meta<bench::Call_site> {
    static constexpr auto value = object(&bench::Call_site::stack, &bench::Call_site::allocations, &bench::Call_site::bytes);
};

template <>
struct glz::meta<bench::Note> {
    static constexpr auto value = object(&bench::Note::defects, &bench::Note::sites);
};

template <>
struct glz::meta<bench::Defect> {
    using enum bench::Defect;
    static constexpr auto value = enumerate(efficiency_core, host_stopped_counting, thermal_change);
};

namespace bench {

namespace {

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

auto resolve_sites(std::span<const bench_site> sites, double iterations) -> std::vector<Call_site> {
    const auto addresses_of = [](const bench_site& site) static {
        return std::span{site.stack}
               | std::views::take_while([](const void* address) static { return address != nullptr; })
               | std::views::transform([](const void* address) static { return std::bit_cast<cpptrace::frame_ptr>(address) - 1U; });
    };
    auto addresses = sites | std::views::transform(addresses_of) | std::views::join | std::ranges::to<std::vector>();
    std::ranges::sort(addresses);
    const auto duplicates = std::ranges::unique(addresses);
    addresses.erase(duplicates.begin(), duplicates.end());
    const auto trace = addresses.empty() ? cpptrace::stacktrace{} : cpptrace::raw_trace{.frames = std::move(addresses)}.resolve();
    auto frames =
        trace.frames | std::views::chunk_by([](const cpptrace::stacktrace_frame& frame, const cpptrace::stacktrace_frame&) static { return frame.is_inline; }) | std::ranges::to<std::vector>();
    const auto address_of = [](const auto& group) static { return group.back().raw_address; };
    std::ranges::sort(frames, {}, address_of);
    const auto symbols_at = [&](cpptrace::frame_ptr address) -> std::span<const cpptrace::stacktrace_frame> {
        const auto found = std::ranges::lower_bound(frames, address, {}, address_of);
        return found != frames.end() && address_of(*found) == address ? std::span{*found} : std::span<const cpptrace::stacktrace_frame>{};
    };
    const auto resolved = [&](const bench_site& site) {
        return Call_site{
            .stack = addresses_of(site)
                     | std::views::transform(symbols_at)
                     | std::views::join
                     | std::views::transform(&cpptrace::stacktrace_frame::symbol)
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

auto contain(std::invocable auto operation, std::invocable<std::string_view> auto failure) noexcept -> int try { return std::invoke(operation); } catch (const std::exception& error) {
    return std::invoke(failure, error.what());
} catch (...) {
    return std::invoke(failure, "benchmark: unknown exception");
}

auto counting_environment() -> std::string {
    constexpr std::string_view stated{BENCH_COUNTING_VALUE};
    const auto ledger = cpptrace::raw_trace{.frames = {std::bit_cast<cpptrace::frame_ptr>(&bench_ledger_start)}}.resolve_object_trace();
    const auto interposer = std::filesystem::path{ledger.frames.front().object_path}.replace_filename(stated);
    const std::array rows{std::pair<std::string_view, std::string>{BENCH_COUNTING_VARIABLE, std::filesystem::is_regular_file(interposer) ? interposer.string() : std::string{stated}}};
    return glz::ex::write_json(rows | std::views::filter([](const auto& row) static { return !row.second.empty(); }) | std::ranges::to<std::map>());
}

}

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
        struct Recording {
            Recording() noexcept { bench_ledger_start(); }

            Recording(Recording&&) = delete;
            auto operator=(Recording&&) -> Recording& = delete;

            ~Recording() { bench_ledger_stop(); }
        };

        static constexpr bool average_threads{false};

        std::optional<Recording> recording;
        bool footprint_complete{true};

        Allocation() noexcept { bench_ledger_clear(); }

        auto begin() noexcept -> Reading {
            const bool reset = reset_footprint();
            const auto baseline = ledger_reading();
            recording.emplace();
            return reset ? baseline : baseline.with(Quantity::footprint_bytes, std::numeric_limits<double>::quiet_NaN());
        }

        auto accumulate(const Reading& previous, const Reading& baseline) noexcept -> Reading {
            recording.reset();
            const auto ended = ledger_reading();
            const auto growth = ended[Quantity::footprint_bytes] - baseline[Quantity::footprint_bytes];
            footprint_complete = footprint_complete && std::isfinite(growth);
            const auto next = previous.after(baseline, ended.with(Quantity::footprint_bytes, growth), Reading::none());
            constexpr auto unavailable = std::numeric_limits<double>::quiet_NaN();
            return next.with(Quantity::footprint_bytes, footprint_complete ? next[Quantity::footprint_bytes] : unavailable)
                .with(Quantity::peak_bytes, std::isfinite(next[Quantity::live_bytes]) ? next[Quantity::peak_bytes] : unavailable);
        }

        static auto note(const Reading& total, int) -> std::expected<Note, std::string> {
            const auto read = [&] -> std::expected<Note, std::string> {
                const auto storage = std::make_unique_for_overwrite<std::array<bench_site, bench_site_capacity>>();
                const auto [required, still_recording] = bench_ledger_copy_sites(storage->data(), storage->size());
                const auto sites = [&] { return Note{.defects = {}, .sites = resolve_sites(std::span{*storage}.first(required), total[Quantity::iterations])}; };
                return still_recording ? std::expected<Note, std::string>{std::unexpect, "Allocation call sites require stopped counting"} : sites();
            };
            const auto missing = std::ranges::find_if(published, [&](const Published& row) { return row.allocation_required && !std::isfinite(total[row.value]); });
            return missing == published.end()
                       ? read()
                       : std::expected<Note, std::string>{
                             std::unexpect, std::format("Allocation trace could not report {}. Check allocator logger ownership and whether the allocator exposes block sizes.", missing->metric.name)
                         };
        }
    };

    struct Hardware {
        static constexpr bool average_threads{true};

        std::function<Reading()> sample{thread_meter()};
        Reading overhead{[this] {
            const auto probe = [this] {
                const auto baseline = sample();
                return Reading::none().after(baseline, sample(), Reading::none());
            };
            return std::ranges::fold_left(std::views::indices(overhead_probes), probe(), [&probe](const Reading& held, std::size_t) { return held.least(probe()); });
        }()};
        std::optional<Thermal> thermal{Hosting::thermal()};
        bool interrupted{false};

        auto begin() const -> Reading { return sample(); }

        auto accumulate(const Reading& previous, const Reading& baseline) -> Reading {
            constexpr std::array counters{
                Quantity::instructions, Quantity::cycles, Quantity::performance_instructions, Quantity::performance_cycles, Quantity::energy_nj, Quantity::branch_misses, Quantity::cache_misses
            };
            const auto ended = sample();
            const auto next = previous.after(baseline, ended, overhead);
            interrupted = interrupted || std::ranges::any_of(counters, [&](Quantity counter) {
                const bool present = std::isfinite(overhead[counter]) || std::isfinite(baseline[counter]) || std::isfinite(ended[counter]);
                return present && (!std::isfinite(next[counter]) || ended[counter] < baseline[counter]);
            });
            return next;
        }

        auto note(const Reading& reading, int threads) const -> Note {
            constexpr double settled_cycles = 100'000.0;
            constexpr double minimum_performance_share = 0.98;
            const std::array defects{
                Defect_check{
                    .triggered = threads == 1 && reading[Quantity::cycles] > settled_cycles && reading[Quantity::performance_cycles] < minimum_performance_share * reading[Quantity::cycles],
                    .defect = Defect::efficiency_core
                },
                Defect_check{.triggered = interrupted, .defect = Defect::host_stopped_counting},
                Defect_check{.triggered = Hosting::thermal() != thermal, .defect = Defect::thermal_change}
            };
            return Note{.defects = defects | std::views::filter(&Defect_check::triggered) | std::views::transform(&Defect_check::defect) | std::ranges::to<std::vector>(), .sites = {}};
        }
    };

    template <typename Meter>
    explicit Session(std::in_place_type_t<Meter> type)
        : meter{type} {}

    std::variant<Allocation, Hardware> meter;
    std::optional<Reading> began{};
    Reading total{Reading::none()};
};

Measurement::Measurement(benchmark::State& state)
    : state_{state}, session_{[&] {
          const bool counting = !state.skipped() && bench_ledger_hooked();
          const auto unsupported = counting && state.threads() != 1 ? std::make_optional<std::string>("Process-wide allocation counting requires one benchmark worker") : std::nullopt;
          std::ranges::for_each(unsupported, [&state](const std::string& reason) { state.SkipWithError(reason); });
          const auto open = [counting] { return counting ? std::make_unique<Session>(std::in_place_type<Session::Allocation>) : std::make_unique<Session>(std::in_place_type<Session::Hardware>); };
          return state.skipped() ? nullptr : open();
      }()} {}

Measurement::~Measurement() = default;

auto Measurement::resume() -> void {
    const auto idle = session_ && !session_->began && !state_.skipped() ? std::make_optional(std::ref(*session_)) : std::nullopt;
    std::ranges::for_each(idle, [](Session& session) static { session.began = session.meter.visit([](auto& meter) static { return meter.begin(); }); });
}

auto Measurement::pause() -> void {
    const auto active = session_ ? std::exchange(session_->began, std::nullopt) : std::nullopt;
    std::ranges::for_each(active, [this](const Reading& began) { session_->total = session_->meter.visit([&](auto& meter) { return meter.accumulate(session_->total, began); }); });
}

auto Measurement::publish() -> void {
    pause();
    const double iterations = session_ && !state_.skipped() ? static_cast<double>(state_.iterations()) : 0.0;
    const auto measured = iterations > 0.0 ? std::make_optional(session_->total.with(Quantity::iterations, iterations)) : std::nullopt;
    std::ranges::for_each(measured, [this](const Reading& total) {
        session_->meter.visit([&]<typename Meter>(const Meter& meter) {
            const std::expected<Note, std::string> note = meter.note(total, state_.threads());
            const auto publish = [&](const Note& ready) {
                const auto counter = [&](const Published& row) -> std::optional<std::pair<std::string_view, benchmark::Counter>> {
                    const double denominator = row.per.transform([&total](Quantity per) { return total[per]; }).value_or(1.0);
                    const double value = denominator > 0.0 ? total[row.value] / denominator : std::numeric_limits<double>::quiet_NaN();
                    const auto flags = Meter::average_threads && row.per ? benchmark::Counter::kAvgThreads : benchmark::Counter::kDefaults;
                    return std::isfinite(value) ? std::optional{std::pair{row.metric.name, benchmark::Counter{value, flags}}} : std::nullopt;
                };
                std::ranges::for_each(
                    published | std::views::transform(counter) | std::views::join, [this](const auto& entry) { state_.counters.insert_or_assign(std::string{entry.first}, entry.second); });
                state_.counters["invalid"] = ready.defects.empty() ? 0.0 : 1.0;
                const auto label = !ready.defects.empty() || !ready.sites.empty() ? std::optional{glz::ex::write_json(ready)} : std::nullopt;
                std::ranges::for_each(label, [this](const std::string& value) { state_.SetLabel(value); });
            };
            note ? publish(*note) : state_.SkipWithError(note.error());
        });
    });
}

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

auto run(std::span<char*> arguments, const Host& host, const std::function<void(std::string_view)>& report) noexcept -> int {
    const auto fail = [&report](std::string_view reason) noexcept {
        return contain(
            [&] {
                report(reason);
                return EXIT_FAILURE;
            },
            [](std::string_view) static noexcept { return EXIT_FAILURE; });
    };
    const auto execute = [&host] {
        const Hosting hosting{host};
        benchmark::AddCustomContext("counting_environment", counting_environment());
        benchmark::AddCustomContext("counting", bench_ledger_hooked() ? "true" : "false");
        host.prepare();
        describe("measurement", std::views::concat(published | std::views::transform(&Published::metric), beside) | std::ranges::to<std::vector>());
        benchmark::AddCustomContext("compiler", __VERSION__);
        register_benchmarks();
        return benchmark::RunSpecifiedBenchmarks() > 0U ? EXIT_SUCCESS : EXIT_FAILURE;
    };
    const auto launch = [&] {
        auto argv = std::views::concat(arguments, std::ranges::single_view<char*>{nullptr}) | std::ranges::to<std::vector>();
        auto count = static_cast<int>(arguments.size());
        benchmark::MaybeReenterWithoutASLR(count, argv.data());
        benchmark::Initialize(&count, argv.data());
        const struct Shutdown {
            ~Shutdown() { benchmark::Shutdown(); }
        } shutdown{};
        return benchmark::ReportUnrecognizedArguments(count, argv.data()) ? EXIT_FAILURE : execute();
    };
    const bool valid = !arguments.empty() && std::in_range<int>(arguments.size()) && std::ranges::all_of(arguments, std::identity{});
    return valid ? contain(launch, fail) : fail("benchmark requires a program name and a valid argument vector");
}

}
