#pragma once

#include <benchmark/state.h>

#ifdef __APPLE__
#include <benchmark/counter.h>
#include <sys/resource.h>

#include <cstdint>
#include <optional>
#include <vector>
#endif

#include "bench/allocation_tracker.hpp"

namespace rasm::bench {

// --- [SERVICES] ------------------------------------------------------------------------

class Pmu_scope final {
public:
    explicit Pmu_scope(benchmark::State& state [[clang::lifetimebound]]);

    Pmu_scope(Pmu_scope&&) = delete;
    auto operator=(Pmu_scope&&) -> Pmu_scope& = delete;

    ~Pmu_scope() noexcept;

    auto pause() noexcept -> void;
    auto resume() noexcept -> void;

private:
#ifdef __APPLE__
    benchmark::State& state_;
    std::optional<rusage_info_v6> start_;
    rusage_info_v6 total_{};
    std::int64_t footprint_change_{};
    std::vector<benchmark::Counter*> counters_;
    benchmark::Counter* e_instructions_;
    benchmark::Counter* footprint_delta_;
#endif
};

class Scoped_measurement_pause final {
public:
    Scoped_measurement_pause(benchmark::State& state [[clang::lifetimebound]], Pmu_scope& pmu [[clang::lifetimebound]]) noexcept
        : state_{state}, timing_{state}, pmu_{pmu} {
        pmu_.pause();
        pause_allocation_window();
    }

    Scoped_measurement_pause(Scoped_measurement_pause&&) = delete;
    auto operator=(Scoped_measurement_pause&&) -> Scoped_measurement_pause& = delete;

    ~Scoped_measurement_pause() noexcept {
        if (!state_.skipped()) {
            resume_allocation_window();
            pmu_.resume();
        }
    }

private:
    benchmark::State& state_;
    benchmark::ScopedPauseTiming timing_;
    Pmu_scope& pmu_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto pin_performance_core() noexcept -> bool;

}
