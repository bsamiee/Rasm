#include "bench/pmu_counters.hpp"

#include <benchmark/counter.h>
#include <benchmark/state.h>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <format>
#include <optional>
#include <ranges>
#include <span>

#ifdef __APPLE__
#include <libproc.h>
#include <sys/resource.h>
#include <sys/sysctl.h>
#include <unistd.h>

#include <bit>
#include <utility>
#elifdef __linux__
#include <sys/resource.h>

#include <filesystem>
#include <fstream>
#include <string>
#include <system_error>

#include "bench/pmu_linux.h"
#endif

#include "bench/allocation_tracker.hpp"
#include "bench/host.hpp"
#include "bench/oracle.hpp"

#ifdef __APPLE__
extern "C" {
auto thread_selfcounts(int type, void* buffer, std::size_t size) -> int;
auto proc_reset_footprint_interval(pid_t pid) -> int;
}
#endif

namespace rasm::bench {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto ratio(std::uint64_t numerator, std::uint64_t denominator) noexcept -> double { return denominator > 0U ? static_cast<double>(numerator) / static_cast<double>(denominator) : 0.0; }

auto verify_thermal(benchmark::State& state, Thermal_state before) -> void {
    const Thermal_state after = thermal_state();
    std::ranges::for_each(after > before ? std::optional{after} : std::nullopt, [&state, before](Thermal_state risen) {
        verify_oracle(state, false, std::format("thermal state rose from {} to {} during the loop", magic_enum::enum_name(before), magic_enum::enum_name(risen)));
    });
}

#ifdef __APPLE__

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr int thsc_time_energy_cpi_per_perf_level = 6;
constexpr std::size_t max_perf_levels = 8U;
constexpr std::uint64_t spill_check_cycles = 100'000U;
constexpr double minimum_pcore_ratio = 0.98;

// --- [MODELS] --------------------------------------------------------------------------

struct Thread_counts {
    std::uint64_t instructions;
    std::uint64_t cycles;
    std::uint64_t user_time_mach;
    std::uint64_t system_time_mach;
    std::uint64_t energy_nj;
};

static_assert(sizeof(Thread_counts) == 5U * sizeof(std::uint64_t));

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto cpi_of(const Thread_counts& counts) noexcept -> Cpi { return {.instructions = counts.instructions, .cycles = counts.cycles, .energy_nj = counts.energy_nj}; }

constexpr auto plus(Cpi left, Cpi right) noexcept -> Cpi {
    return {.instructions = left.instructions + right.instructions, .cycles = left.cycles + right.cycles, .energy_nj = left.energy_nj + right.energy_nj};
}

constexpr auto minus(Cpi after, Cpi before) noexcept -> Cpi {
    const auto delta = [](std::uint64_t end, std::uint64_t start) static noexcept { return std::max(end, start) - start; };
    return {.instructions = delta(after.instructions, before.instructions), .cycles = delta(after.cycles, before.cycles), .energy_nj = delta(after.energy_nj, before.energy_nj)};
}

auto perf_levels() noexcept -> std::size_t {
    std::int32_t count = 0;
    std::size_t size = sizeof(count);
    return sysctlbyname("hw.nperflevels", &count, &size, nullptr, 0U) == 0 && count > 0 ? std::min(static_cast<std::size_t>(count), max_perf_levels) : 1U;
}

auto sample_thread(std::size_t count) noexcept -> std::optional<Cpi_levels> {
    std::array<Thread_counts, max_perf_levels> levels{};
    return thread_selfcounts(thsc_time_energy_cpi_per_perf_level, levels.data(), count * sizeof(Thread_counts)) == 0
               ? std::optional{Cpi_levels{.performance = cpi_of(levels.front()), .total = std::ranges::fold_left(std::span{levels}.first(count) | std::views::transform(cpi_of), Cpi{}, plus)}}
               : std::nullopt;
}

auto interval_footprint() noexcept -> std::optional<std::uint64_t> {
    std::array<rusage_info_t, sizeof(rusage_info_v6) / sizeof(rusage_info_t)> buffer{};
    return proc_pid_rusage(getpid(), RUSAGE_INFO_V6, buffer.data()) == 0 ? std::optional<std::uint64_t>{std::bit_cast<rusage_info_v6>(buffer).ri_interval_max_phys_footprint} : std::nullopt;
}

auto open_window(const benchmark::State&) noexcept -> Pmu_window { return {.levels = perf_levels(), .start = {}, .total = {}}; }

auto publish(benchmark::State& state, const Pmu_window& window) -> void {
    const auto& [performance, total] = window.total;
    const double pcore = ratio(performance.cycles, total.cycles);
    verify_oracle(state, !window.sample_failed, "thread_selfcounts refused the calling thread");
    std::ranges::for_each(total.cycles != 0U ? std::optional{pcore} : std::nullopt, [&](double fraction) {
        state.counters["instructions"] = benchmark::Counter{static_cast<double>(total.instructions), benchmark::Counter::kAvgIterations};
        state.counters["cycles"] = benchmark::Counter{static_cast<double>(total.cycles), benchmark::Counter::kAvgIterations};
        state.counters["energy_nj"] = benchmark::Counter{static_cast<double>(total.energy_nj), benchmark::Counter::kAvgIterations};
        state.counters["ipc"] = benchmark::Counter{ratio(total.instructions, total.cycles), benchmark::Counter::kAvgThreads};
        state.counters["p_ipc"] = benchmark::Counter{ratio(performance.instructions, performance.cycles), benchmark::Counter::kAvgThreads};
        state.counters["p_core_ratio"] = benchmark::Counter{fraction, benchmark::Counter::kAvgThreads};
    });
    verify_oracle(state, total.cycles <= spill_check_cycles || pcore >= minimum_pcore_ratio, "Apple silicon E-core spillover (p_core_ratio below 0.98)");
}

#elifdef __linux__

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array event_names{"instructions", "cycles", "branch-misses", "cache-misses"};
static_assert(event_names.size() == perf_event_count);

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Value = std::uint64_t>
auto read_meter(const std::filesystem::path& path) -> std::optional<Value> {
    std::ifstream stream{path};
    Value value{};
    return stream >> value ? std::optional{value} : std::nullopt;
}

auto interval_footprint() -> std::optional<std::uint64_t> {
    std::ifstream rollup{"/proc/self/smaps_rollup"};
    auto fields = std::views::istream<std::string>(rollup);
    const auto key = std::ranges::find(fields, "Pss:");
    std::uint64_t kib{};
    return key != fields.end() && rollup >> kib ? std::optional{kib * 1024U} : std::nullopt;
}

auto open_window(const benchmark::State& state) -> Pmu_window {
    auto missing = std::views::indices(event_names.size()) | std::views::filter([&](auto index) { return !state.counters.contains(event_names[index]); });
    const auto requested = std::ranges::fold_left(missing, 0U, [](auto mask, auto index) { return mask | (1U << index); });
    std::error_code error;
    const auto packages = std::filesystem::directory_iterator{"/sys/class/powercap", error} | std::views::transform([](const auto& entry) {
        const auto& path = entry.path();
        const auto package = read_meter<std::string>(path / "name").value_or("").starts_with("package-");
        const auto range = read_meter(path / "max_energy_range_uj");
        return package && range && *range > 0U && read_meter(path / "energy_uj") ? std::optional{Energy_meter{.path = path / "energy_uj", .range = *range}} : std::nullopt;
    }) | std::views::join | std::ranges::to<std::vector>();
    return {.group = perf_group_open(requested), .packages = packages};
}

auto publish(benchmark::State& state, const Pmu_window& window) -> void {
    const auto [reading, available] = perf_group_sample(window.group);
    const auto& [count, enabled, running, values] = reading;
    const auto descriptors = std::span{window.group.descriptors};
    const auto opened = [descriptors](auto event) { return descriptors[event] >= 0; };
    auto events = std::views::indices(descriptors.size()) | std::views::filter(opened);
    const auto members = static_cast<std::size_t>(std::ranges::distance(events));
    const bool valid = available && count == members && running > 0U;
    verify_oracle(state, !window.sample_failed && (members == 0U || valid), "perf group could not be scheduled or read");
    std::ranges::for_each(std::views::zip(events, std::span{values}.first(valid ? members : 0U)), [&](const auto& entry) {
        const auto& [index, value] = entry;
        state.counters[event_names[index]] = benchmark::Counter{static_cast<double>(value) * ratio(enabled, running), benchmark::Counter::kAvgIterations};
    });
    const auto ipc = valid && opened(perf_instructions) && opened(perf_cycles) && values[1] != 0U ? std::optional{ratio(values[0], values[1])} : std::nullopt;
    std::ranges::for_each(ipc, [&](double value) { state.counters["ipc"] = value; });
    const auto energy = std::ranges::fold_left(window.packages, std::optional<std::uint64_t>{0U}, [](auto sum, const auto& meter) {
        return sum.and_then([&](auto accumulated) { return meter.microjoules.transform([&](auto value) { return accumulated + value; }); });
    });
    verify_oracle(state, energy.has_value(), "powercap energy counter became unavailable");
    std::ranges::for_each(window.packages.empty() ? std::nullopt : energy,
        [&](auto value) { state.counters["energy_nj"] = benchmark::Counter{static_cast<double>(value) * 1000.0, benchmark::Counter::kAvgIterations}; });
}

#else

constexpr auto open_window(const benchmark::State&) noexcept -> Pmu_window { return {}; }

auto publish(benchmark::State&, const Pmu_window&) -> void {}

#endif

}

// --- [SERVICES] ------------------------------------------------------------------------

Pmu_scope::Pmu_scope(benchmark::State& state)
    : state_{state}, thermal_{thermal_state()}, window_{open_window(state)} {
    resume();
    allocations_ = Allocation_tracker::current();
    std::ranges::for_each(allocations_, &Allocation_tracker::begin_timed_window);
}

auto Pmu_scope::pause() noexcept -> void {
    std::ranges::for_each(allocations_, &Allocation_tracker::pause_timed_window);
#ifdef __APPLE__
    const auto before = std::exchange(window_.start, std::nullopt);
    std::ranges::for_each(state_.skipped() ? std::nullopt : before, [this](const Cpi_levels& start) noexcept {
        const auto after = sample_thread(window_.levels);
        window_.sample_failed |= !after.has_value();
        std::ranges::for_each(after, [this, &start](const Cpi_levels& current) noexcept {
            window_.total = Cpi_levels{
                .performance = plus(window_.total.performance, minus(current.performance, start.performance)),
                .total = plus(window_.total.total, minus(current.total, start.total)),
            };
            window_.footprint_max = window_.footprint_max.and_then(
                [](std::uint64_t peak) noexcept { return interval_footprint().transform([peak](std::uint64_t bytes) noexcept { return std::ranges::max(peak, bytes); }); });
        });
    });
#elifdef __linux__
    window_.sample_failed |= !perf_group_enable(window_.group, false);
    window_.footprint_max = window_.footprint_max.and_then([](auto peak) { return interval_footprint().transform([peak](auto bytes) { return std::ranges::max(peak, bytes); }); });
    std::ranges::for_each(window_.packages, [](Energy_meter& meter) {
        meter.microjoules = meter.microjoules.and_then(
            [&](auto sum) { return meter.start.and_then([&](auto begin) { return read_meter(meter.path).transform([&](auto end) { return sum + (end + meter.range - begin) % meter.range; }); }); });
    });
#endif
}

auto Pmu_scope::resume() noexcept -> void {
    std::ranges::for_each(state_.skipped() ? std::nullopt : std::optional<Pmu_window&>{window_}, [&](auto& window) {
#ifdef __APPLE__
        window.footprint_max = proc_reset_footprint_interval(getpid()) == 0 ? window.footprint_max : std::nullopt;
        window.start = sample_thread(window.levels);
        window.sample_failed |= !window.start.has_value();
#elifdef __linux__
        std::ranges::for_each(window.packages, [](Energy_meter& meter) { meter.start = read_meter(meter.path); });
        window.sample_failed |= !perf_group_enable(window.group, true);
#else
        static_cast<void>(window);
#endif
        std::ranges::for_each(allocations_, &Allocation_tracker::resume_timed_window);
    });
}

auto Pmu_scope::finish() -> void {
    const auto completed = !state_.skipped() && state_.iterations() > 0 ? std::optional<benchmark::State&>{state_} : std::nullopt;
    std::ranges::for_each(completed, [this](benchmark::State&) { pause(); });
    std::ranges::for_each(allocations_, &Allocation_tracker::pause_timed_window);
    allocations_.reset();
    std::ranges::for_each(completed, [this](benchmark::State& state) {
        Allocation_tracker::associate(state);
        publish(state, window_);
#if defined(__APPLE__) || defined(__linux__)
        std::ranges::for_each(window_.footprint_max,
            [&state](auto bytes) { state.counters["footprint_bytes"] = benchmark::Counter{static_cast<double>(bytes), benchmark::Counter::kAvgThreads, benchmark::Counter::kIs1024}; });
        rusage usage{};
#ifdef __APPLE__
        constexpr double unit = 1.0;
#else
        constexpr double unit = 1024.0;
#endif
        const auto peak = getrusage(RUSAGE_SELF, &usage) == 0 ? std::optional{static_cast<double>(usage.ru_maxrss) * unit} : std::nullopt;
        std::ranges::for_each(peak, [&](double value) { state.counters["resident_peak_bytes"] = value; });
#endif
        verify_thermal(state, thermal_);
    });
}

Pmu_scope::~Pmu_scope() noexcept {
    std::ranges::for_each(allocations_, &Allocation_tracker::pause_timed_window);
#ifdef __linux__
    perf_group_close(window_.group);
#endif
}

}
