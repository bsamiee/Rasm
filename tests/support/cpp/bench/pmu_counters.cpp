#include "bench/pmu_counters.hpp"

#include <benchmark/counter.h>
#include <benchmark/state.h>

#ifdef __APPLE__
#include <libproc.h>
#include <pthread/qos.h>
#include <sys/qos.h>
#include <sys/resource.h>
#include <unistd.h>
#endif

#include <optional>

namespace rasm::bench {

// --- [SERVICES] ------------------------------------------------------------------------

Pmu_scope::Pmu_scope(benchmark::State& state)
    : state_{state} {
    if (const std::optional<Pmu_sample> sample = read_pmu_sample()) {
        start_ = *sample;
        instructions_ = &state_.counters["instructions_per_iter"];
        cycles_ = &state_.counters["cycles_per_iter"];
        ipc_ = &state_.counters["ipc"];
        phys_footprint_ = &state_.counters["phys_footprint_bytes"];
    }
}

Pmu_scope::~Pmu_scope() noexcept {
    if (instructions_ == nullptr || state_.skipped() || state_.iterations() == 0) {
        return;
    }
    if (const std::optional<Pmu_sample> sample = read_pmu_sample()) {
        const Pmu_delta delta = pmu_delta(start_, *sample);
        *instructions_ = benchmark::Counter{static_cast<double>(delta.instructions), benchmark::Counter::kAvgIterations};
        *cycles_ = benchmark::Counter{static_cast<double>(delta.cycles), benchmark::Counter::kAvgIterations};
        *ipc_ = benchmark::Counter{delta.ipc(), benchmark::Counter::kDefaults};
        *phys_footprint_ = benchmark::Counter{static_cast<double>(delta.phys_footprint_bytes), benchmark::Counter::kDefaults, benchmark::Counter::kIs1024};
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto read_pmu_sample() noexcept -> std::optional<Pmu_sample> {
#ifdef __APPLE__
    rusage_info_v4 info{};
    if (proc_pid_rusage(getpid(), RUSAGE_INFO_V4, static_cast<rusage_info_t*>(static_cast<void*>(&info))) != 0) {
        return std::nullopt;
    }
    return Pmu_sample{
        .instructions = info.ri_instructions,
        .cycles = info.ri_cycles,
        .phys_footprint_bytes = info.ri_phys_footprint,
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
}

auto pin_performance_core() noexcept -> bool {
#ifdef __APPLE__
    return pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0) == 0;
#else
    return false;
#endif
}

}
