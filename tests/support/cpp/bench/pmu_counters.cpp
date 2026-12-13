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

auto open_window() noexcept -> Pmu_window { return {.levels = perf_levels(), .start = {}, .total = {}}; }

auto publish(benchmark::State& state, const Pmu_window& window) -> void {
    const auto& [performance, total] = window.total;
    const double pcore = ratio(performance.cycles, total.cycles);
    std::ranges::for_each(window.footprint_max,
        [&state](std::uint64_t bytes) { state.counters["footprint_bytes"] = benchmark::Counter{static_cast<double>(bytes), benchmark::Counter::kAvgThreads, benchmark::Counter::kIs1024}; });
    verify_oracle(state, !window.sample_failed, "thread_selfcounts refused the calling thread");
    if (total.cycles != 0U) {
        state.counters["instructions"] = benchmark::Counter{static_cast<double>(total.instructions), benchmark::Counter::kAvgIterations};
        state.counters["cycles"] = benchmark::Counter{static_cast<double>(total.cycles), benchmark::Counter::kAvgIterations};
        state.counters["energy_nj"] = benchmark::Counter{static_cast<double>(total.energy_nj), benchmark::Counter::kAvgIterations};
        state.counters["ipc"] = benchmark::Counter{ratio(total.instructions, total.cycles), benchmark::Counter::kAvgThreads};
        state.counters["p_ipc"] = benchmark::Counter{ratio(performance.instructions, performance.cycles), benchmark::Counter::kAvgThreads};
        state.counters["p_core_ratio"] = benchmark::Counter{pcore, benchmark::Counter::kAvgThreads};
    }
    verify_oracle(state, total.cycles <= spill_check_cycles || pcore >= minimum_pcore_ratio, "Apple silicon E-core spillover (p_core_ratio below 0.98)");
}

#elifdef __linux__

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array event_names{"instructions", "cycles"};
static_assert(event_names.size() == perf_event_count);

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto opened(int descriptor) noexcept -> bool { return descriptor >= 0; }

auto publish(benchmark::State& state, const perf_window& window) -> void {
    const auto [reading, available] = perf_group_sample(window);
    const auto& [count, enabled, running, values] = reading;
    const auto descriptors = std::span{window.descriptors};
    const auto members = static_cast<std::size_t>(std::ranges::count_if(descriptors, opened));
    verify_oracle(state, !available || (count == members && running > 0U), "perf_event_open counters were never scheduled on a PMU");
    const auto counts = std::ranges::fold_left(std::views::zip(std::views::indices(descriptors.size()) | std::views::filter([descriptors](std::size_t event) { return opened(descriptors[event]); }),
                                                   std::span{values}.first(available && running > 0U ? members : 0U)),
        std::array<std::optional<std::uint64_t>, event_names.size()>{},
        [](auto held, const auto& entry) {
            const auto& [row, value] = entry;
            held[row] = value;
            return held;
        });
    const double scale = ratio(enabled, running);
    std::ranges::for_each(std::views::zip(event_names, counts), [&state, scale](const auto& entry) {
        const auto& [name, value] = entry;
        std::ranges::for_each(
            value, [&state, scale, name](std::uint64_t counted) { state.counters[name] = benchmark::Counter{static_cast<double>(counted) * scale, benchmark::Counter::kAvgIterations}; });
    });
    const auto ipc = counts[perf_instructions].and_then([&counts](std::uint64_t instructions) {
        return counts[perf_cycles].and_then([instructions](std::uint64_t cycles) { return cycles != 0U ? std::optional{ratio(instructions, cycles)} : std::nullopt; });
    });
    std::ranges::for_each(ipc, [&state](double value) { state.counters["ipc"] = benchmark::Counter{value, benchmark::Counter::kAvgThreads}; });
}

#else

constexpr auto open_window() noexcept -> Pmu_window { return {}; }

auto publish(benchmark::State&, const Pmu_window&) -> void {}

#endif

}

// --- [SERVICES] ------------------------------------------------------------------------

Pmu_scope::Pmu_scope(benchmark::State& state)
    : state_{state},
      thermal_{thermal_state()},
#ifdef __linux__
      window_{perf_group_open()},
#else
      window_{open_window()},
#endif
      allocations_{Allocation_tracker::current()} {
    std::ranges::for_each(allocations_, &Allocation_tracker::begin_timed_window);
    resume();
}

auto Pmu_scope::pause() noexcept -> void {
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
    perf_group_enable(window_, false);
#endif
    std::ranges::for_each(allocations_, &Allocation_tracker::pause_timed_window);
}

auto Pmu_scope::resume() noexcept -> void {
    if (state_.skipped()) {
        return;
    }
    std::ranges::for_each(allocations_, &Allocation_tracker::resume_timed_window);
#ifdef __APPLE__
    if (!window_.start) {
        const int reset = proc_reset_footprint_interval(getpid());
        window_.footprint_max = reset == 0 ? window_.footprint_max : std::nullopt;
        window_.start = sample_thread(window_.levels);
        window_.sample_failed |= !window_.start.has_value();
    }
#elifdef __linux__
    perf_group_enable(window_, true);
#endif
}

auto Pmu_scope::finish() -> void {
    const auto completed = !state_.skipped() && state_.iterations() > 0 ? std::optional<benchmark::State&>{state_} : std::nullopt;
    std::ranges::for_each(completed, [this](benchmark::State&) { pause(); });
    std::ranges::for_each(allocations_, &Allocation_tracker::end_timed_window);
    allocations_.reset();
    std::ranges::for_each(completed, [this](benchmark::State& state) {
        publish(state, window_);
        verify_thermal(state, thermal_);
    });
}

Pmu_scope::~Pmu_scope() noexcept {
    std::ranges::for_each(allocations_, &Allocation_tracker::end_timed_window);
#ifdef __linux__
    perf_group_close(window_);
#endif
}

}
