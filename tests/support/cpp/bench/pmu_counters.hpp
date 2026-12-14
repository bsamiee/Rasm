#pragma once

#include <benchmark/state.h>

#ifdef __APPLE__
#include <cstddef>
#include <cstdint>
#elifdef __linux__
#include <cstdint>
#include <filesystem>
#include <vector>

#include "bench/pmu_linux.h"
#endif

#include <optional>

#include "bench/allocation_tracker.hpp"
#include "bench/host.hpp"

namespace rasm::bench {

// --- [MODELS] --------------------------------------------------------------------------

#ifdef __APPLE__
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
    std::size_t levels;
    std::optional<Cpi_levels> start;
    Cpi_levels total;
    std::optional<std::uint64_t> footprint_max{0U};
    bool sample_failed{};
};
#elifdef __linux__
struct Energy_meter {
    std::filesystem::path path;
    std::uint64_t range;
    std::optional<std::uint64_t> start{};
    std::optional<std::uint64_t> microjoules{0U};
};

struct Pmu_window {
    perf_window group;
    std::vector<Energy_meter> packages;
    std::optional<std::uint64_t> footprint_max{0U};
    bool sample_failed{};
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
    auto finish() -> void;

private:
    benchmark::State& state_;
    Thermal_state thermal_;
    Pmu_window window_;
    std::optional<Allocation_tracker&> allocations_;
};

class Scoped_measurement_pause final {
public:
    Scoped_measurement_pause(benchmark::State& state [[clang::lifetimebound]], Pmu_scope& pmu [[clang::lifetimebound]]) noexcept
        : timing_{state}, pmu_{pmu} {
        pmu_.pause();
    }

    Scoped_measurement_pause(Scoped_measurement_pause&&) = delete;
    auto operator=(Scoped_measurement_pause&&) -> Scoped_measurement_pause& = delete;

    ~Scoped_measurement_pause() noexcept { pmu_.resume(); }

private:
    benchmark::ScopedPauseTiming timing_;
    Pmu_scope& pmu_;
};

}
