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

#include <optional>

#include "bench/allocation_tracker.hpp"

namespace rasm::bench {

// --- [SERVICES] ------------------------------------------------------------------------

Pmu_scope::Pmu_scope(benchmark::State& state)
    : state_{state} {
    if (const std::optional<Pmu_sample> probe = read_pmu_sample()) {
        instructions_ = &state_.counters["instructions_per_iter"];
        cycles_ = &state_.counters["cycles_per_iter"];
        ipc_ = &state_.counters["ipc"];
        phys_footprint_ = &state_.counters["phys_footprint_bytes"];
        idle_wakeups_ = &state_.counters["idle_wakeups"];
        if (probe->version >= 6U) {
            p_instructions_ = &state_.counters["p_instructions_per_iter"];
            p_cycles_ = &state_.counters["p_cycles_per_iter"];
            e_instructions_ = &state_.counters["e_instructions_per_iter"];
            pcore_ratio_ = &state_.counters["pcore_ratio"];
            energy_nj_ = &state_.counters["energy_nj_per_iter"];
            p_energy_nj_ = &state_.counters["p_energy_nj_per_iter"];
            interval_max_phys_footprint_ = &state_.counters["interval_max_phys_footprint_bytes"];
        }
        if (const std::optional<Pmu_sample> sample = read_pmu_sample()) {
            start_ = *sample;
        } else {
            instructions_ = nullptr;
        }
    }
    begin_allocation_window();
}

Pmu_scope::~Pmu_scope() noexcept {
    end_allocation_window();
    if (instructions_ == nullptr || state_.skipped() || state_.iterations() == 0) {
        return;
    }
    if (const std::optional<Pmu_sample> sample = read_pmu_sample()) {
        const Pmu_delta delta = pmu_delta(start_, *sample);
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
        }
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

auto publish_pmu_counters(benchmark::State& state, Pmu_delta delta) -> void {
    state.counters["instructions_per_iter"] = benchmark::Counter{static_cast<double>(delta.instructions), benchmark::Counter::kAvgIterations};
    state.counters["cycles_per_iter"] = benchmark::Counter{static_cast<double>(delta.cycles), benchmark::Counter::kAvgIterations};
    state.counters["ipc"] = benchmark::Counter{delta.ipc(), benchmark::Counter::kDefaults};
    state.counters["phys_footprint_bytes"] = benchmark::Counter{static_cast<double>(delta.phys_footprint_bytes), benchmark::Counter::kDefaults, benchmark::Counter::kIs1024};
    state.counters["idle_wakeups"] = benchmark::Counter{static_cast<double>(delta.pkg_idle_wakeups), benchmark::Counter::kDefaults};
    if (delta.version >= 6U) {
        state.counters["p_instructions_per_iter"] = benchmark::Counter{static_cast<double>(delta.p_instructions), benchmark::Counter::kAvgIterations};
        state.counters["p_cycles_per_iter"] = benchmark::Counter{static_cast<double>(delta.p_cycles), benchmark::Counter::kAvgIterations};
        state.counters["e_instructions_per_iter"] = benchmark::Counter{static_cast<double>(delta.e_instructions()), benchmark::Counter::kAvgIterations};
        state.counters["pcore_ratio"] = benchmark::Counter{delta.pcore_ratio(), benchmark::Counter::kDefaults};
        state.counters["energy_nj_per_iter"] = benchmark::Counter{static_cast<double>(delta.energy_nj), benchmark::Counter::kAvgIterations};
        state.counters["p_energy_nj_per_iter"] = benchmark::Counter{static_cast<double>(delta.p_energy_nj), benchmark::Counter::kAvgIterations};
        state.counters["interval_max_phys_footprint_bytes"] =
            benchmark::Counter{static_cast<double>(delta.interval_max_phys_footprint_bytes), benchmark::Counter::kDefaults, benchmark::Counter::kIs1024};
    }
}

auto pin_performance_core() noexcept -> bool {
#ifdef __APPLE__
    return pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0) == 0;
#else
    return false;
#endif
}

}
