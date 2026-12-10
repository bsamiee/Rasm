#include "bench/pmu_counters.hpp"

#include <benchmark/counter.h>
#include <benchmark/state.h>

#ifdef __APPLE__
#include <libproc.h>
#include <pthread/qos.h>
#include <sys/qos.h>
#include <sys/resource.h>
#include <unistd.h>

#include <array>
#include <bit>
#endif

#include <cstdint>
#include <optional>

#include "bench/allocation_tracker.hpp"

namespace rasm::bench {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

#if defined(__APPLE__) && defined(__aarch64__)
constexpr std::uint64_t pcore_guard_min_instructions = 100'000U;
constexpr double pcore_guard_min_ratio = 0.98;
#endif

}

// --- [SERVICES] ------------------------------------------------------------------------

Pmu_scope::Pmu_scope(benchmark::State& state)
    : state_{state} {
#if defined(__APPLE__) && (defined(RUSAGE_INFO_V6) || defined(RUSAGE_INFO_V4))
    instructions_ = &state_.counters["instructions_per_iter"];
    cycles_ = &state_.counters["cycles_per_iter"];
    ipc_ = &state_.counters["ipc"];
    phys_footprint_ = &state_.counters["phys_footprint_bytes"];
    idle_wakeups_ = &state_.counters["idle_wakeups"];
#ifdef RUSAGE_INFO_V6
    p_instructions_ = &state_.counters["p_instructions_per_iter"];
    p_cycles_ = &state_.counters["p_cycles_per_iter"];
    e_instructions_ = &state_.counters["e_instructions_per_iter"];
    pcore_ratio_ = &state_.counters["pcore_ratio"];
    energy_nj_ = &state_.counters["energy_nj_per_iter"];
    p_energy_nj_ = &state_.counters["p_energy_nj_per_iter"];
    interval_max_phys_footprint_ = &state_.counters["interval_max_phys_footprint_bytes"];
#endif
    begin_allocation_window();
    if (const std::optional<Pmu_sample> sample = read_pmu_sample()) {
        start_ = *sample;
    } else {
        instructions_ = nullptr;
        state_.SkipWithError("Unable to read process PMU counters");
    }
#else
    begin_allocation_window();
#endif
}

auto Pmu_scope::accumulate_segment() noexcept -> void {
    if (const std::optional<Pmu_sample> sample = read_pmu_sample()) {
        accumulated_ = combine_pmu_deltas(accumulated_, pmu_delta(start_, *sample));
    } else {
        instructions_ = nullptr;
        state_.SkipWithError("Unable to read process PMU counters");
    }
}

auto Pmu_scope::pause() noexcept -> void {
    if (instructions_ == nullptr || paused_) {
        return;
    }
    accumulate_segment();
    paused_ = true;
}

auto Pmu_scope::resume() noexcept -> void {
    if (instructions_ == nullptr || !paused_) {
        return;
    }
    if (const std::optional<Pmu_sample> sample = read_pmu_sample()) {
        start_ = *sample;
        paused_ = false;
    } else {
        instructions_ = nullptr;
        state_.SkipWithError("Unable to read process PMU counters");
    }
}

Pmu_scope::~Pmu_scope() noexcept {
    if (instructions_ != nullptr && !state_.skipped() && state_.iterations() > 0 && !paused_) {
        accumulate_segment();
    }
    end_allocation_window();
    if (instructions_ == nullptr || state_.skipped() || state_.iterations() == 0) {
        return;
    }
    const Pmu_delta delta = accumulated_;
    *instructions_ = benchmark::Counter{static_cast<double>(delta.instructions), benchmark::Counter::kAvgIterations};
    *cycles_ = benchmark::Counter{static_cast<double>(delta.cycles), benchmark::Counter::kAvgIterations};
    *ipc_ = benchmark::Counter{delta.ipc(), benchmark::Counter::kDefaults};
    *phys_footprint_ = benchmark::Counter{static_cast<double>(delta.phys_footprint_bytes), benchmark::Counter::kDefaults, benchmark::Counter::kIs1024};
    *idle_wakeups_ = benchmark::Counter{static_cast<double>(delta.pkg_idle_wakeups), benchmark::Counter::kDefaults};
    if (delta.version >= 6U && p_instructions_ != nullptr) {
        *p_instructions_ = benchmark::Counter{static_cast<double>(delta.p_instructions), benchmark::Counter::kAvgIterations};
        *p_cycles_ = benchmark::Counter{static_cast<double>(delta.p_cycles), benchmark::Counter::kAvgIterations};
        *e_instructions_ = benchmark::Counter{static_cast<double>(delta.e_instructions()), benchmark::Counter::kAvgIterations};
        *pcore_ratio_ = benchmark::Counter{delta.pcore_ratio(), benchmark::Counter::kDefaults};
        *energy_nj_ = benchmark::Counter{static_cast<double>(delta.energy_nj), benchmark::Counter::kAvgIterations};
        *p_energy_nj_ = benchmark::Counter{static_cast<double>(delta.p_energy_nj), benchmark::Counter::kAvgIterations};
        *interval_max_phys_footprint_ = benchmark::Counter{static_cast<double>(delta.interval_max_phys_footprint_bytes), benchmark::Counter::kDefaults, benchmark::Counter::kIs1024};
#if defined(__APPLE__) && defined(__aarch64__)
        if (delta.instructions > pcore_guard_min_instructions && delta.pcore_ratio() < pcore_guard_min_ratio) {
            state_.SkipWithError("Apple Silicon E-core spillover detected (pcore_ratio < 0.98)");
        }
#endif
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto read_pmu_sample() noexcept -> std::optional<Pmu_sample> {
#if defined(__APPLE__) && defined(RUSAGE_INFO_V6)
    static_assert(sizeof(rusage_info_v6) % sizeof(rusage_info_t) == 0U);
    static_assert(alignof(rusage_info_v6) <= alignof(rusage_info_t));
    std::array<rusage_info_t, sizeof(rusage_info_v6) / sizeof(rusage_info_t)> buffer{};
    if (proc_pid_rusage(getpid(), RUSAGE_INFO_V6, buffer.data()) != 0) {
        return std::nullopt;
    }
    const auto info = std::bit_cast<rusage_info_v6>(buffer);
    return Pmu_sample{
        .instructions = info.ri_instructions,
        .cycles = info.ri_cycles,
        .p_instructions = info.ri_pinstructions,
        .p_cycles = info.ri_pcycles,
        .energy_nj = info.ri_energy_nj,
        .p_energy_nj = info.ri_penergy_nj,
        .phys_footprint_bytes = info.ri_phys_footprint,
        .interval_max_phys_footprint_bytes = info.ri_interval_max_phys_footprint,
        .lifetime_max_phys_footprint_bytes = info.ri_lifetime_max_phys_footprint,
        .pkg_idle_wakeups = info.ri_pkg_idle_wkups,
        .version = 6U,
    };
#elif defined(__APPLE__) && defined(RUSAGE_INFO_V4)
    static_assert(sizeof(rusage_info_v4) % sizeof(rusage_info_t) == 0U);
    static_assert(alignof(rusage_info_v4) <= alignof(rusage_info_t));
    std::array<rusage_info_t, sizeof(rusage_info_v4) / sizeof(rusage_info_t)> buffer{};
    if (proc_pid_rusage(getpid(), RUSAGE_INFO_V4, buffer.data()) != 0) {
        return std::nullopt;
    }
    const auto info = std::bit_cast<rusage_info_v4>(buffer);
    return Pmu_sample{
        .instructions = info.ri_instructions,
        .cycles = info.ri_cycles,
        .phys_footprint_bytes = info.ri_phys_footprint,
        .lifetime_max_phys_footprint_bytes = info.ri_lifetime_max_phys_footprint,
        .pkg_idle_wakeups = info.ri_pkg_idle_wkups,
        .version = 4U,
    };
#else
    return std::nullopt;
#endif
}

auto pin_performance_core() noexcept -> bool {
#ifdef __APPLE__
    return pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0) == 0;
#else
    return false;
#endif
}

}
