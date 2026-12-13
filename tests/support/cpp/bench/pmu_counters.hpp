#pragma once

#include <benchmark/state.h>

#include <array>
#include <cstdint>
#include <optional>

#include "bench/allocation_tracker.hpp"
#include "bench/host.hpp"

namespace rasm::bench {

// --- [MODELS] --------------------------------------------------------------------------

#if defined(__APPLE__)
struct Cpi {
    std::uint64_t instructions;
    std::uint64_t cycles;
    std::uint64_t energy_nj;
};

struct Cpi_levels {
    Cpi performance;
    Cpi total;
};

struct Pmu_window {
    std::optional<Cpi_levels> start;
    Cpi_levels total;
    std::uint64_t footprint_max;
};
#elif defined(__linux__)
struct Pmu_window {
    std::array<int, 2> descriptors;
};
#else
struct Pmu_window {};
#endif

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
    benchmark::State& state_;
    Thermal_state thermal_;
    Pmu_window window_;
};

class Scoped_measurement_pause final {
public:
    Scoped_measurement_pause(benchmark::State& state [[clang::lifetimebound]], Pmu_scope& pmu [[clang::lifetimebound]]) noexcept
        : timing_{state}, state_{state}, pmu_{pmu} {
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
    benchmark::ScopedPauseTiming timing_;
    benchmark::State& state_;
    Pmu_scope& pmu_;
};

}
