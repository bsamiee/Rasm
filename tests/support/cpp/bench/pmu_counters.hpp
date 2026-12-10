#pragma once

#include <benchmark/counter.h>
#include <benchmark/state.h>

#include <algorithm>
#include <cstdint>
#include <limits>
#include <optional>

namespace rasm::bench {

// --- [MODELS] --------------------------------------------------------------------------

struct Pmu_sample {
    std::uint64_t instructions{0U};
    std::uint64_t cycles{0U};
    std::uint64_t phys_footprint_bytes{0U};

    constexpr auto operator==(const Pmu_sample&) const noexcept -> bool = default;
};

struct Pmu_delta {
    std::uint64_t instructions{0U};
    std::uint64_t cycles{0U};
    std::uint64_t phys_footprint_bytes{0U};
    std::int64_t phys_footprint_delta_bytes{0};

    constexpr auto ipc() const noexcept -> double { return cycles > 0U ? static_cast<double>(instructions) / static_cast<double>(cycles) : 0.0; }

    constexpr auto operator==(const Pmu_delta&) const noexcept -> bool = default;
};

// --- [SERVICES] ------------------------------------------------------------------------

class Pmu_scope final {
public:
    explicit Pmu_scope(benchmark::State& state [[clang::lifetimebound]]);

    Pmu_scope(const Pmu_scope&) = delete;
    Pmu_scope(Pmu_scope&&) = delete;
    auto operator=(const Pmu_scope&) -> Pmu_scope& = delete;
    auto operator=(Pmu_scope&&) -> Pmu_scope& = delete;

    ~Pmu_scope() noexcept;

private:
    benchmark::State& state_;
    benchmark::Counter* instructions_{nullptr};
    benchmark::Counter* cycles_{nullptr};
    benchmark::Counter* ipc_{nullptr};
    benchmark::Counter* phys_footprint_{nullptr};
    Pmu_sample start_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto pmu_delta(Pmu_sample before, Pmu_sample after) noexcept -> Pmu_delta {
    const std::uint64_t instructions = after.instructions >= before.instructions ? after.instructions - before.instructions : 0U;
    const std::uint64_t cycles = after.cycles >= before.cycles ? after.cycles - before.cycles : 0U;
    constexpr auto max_signed = static_cast<std::uint64_t>(std::numeric_limits<std::int64_t>::max());
    const std::int64_t footprint_delta = after.phys_footprint_bytes >= before.phys_footprint_bytes
                                             ? static_cast<std::int64_t>(std::ranges::min(after.phys_footprint_bytes - before.phys_footprint_bytes, max_signed))
                                             : -static_cast<std::int64_t>(std::ranges::min(before.phys_footprint_bytes - after.phys_footprint_bytes, max_signed));
    return Pmu_delta{
        .instructions = instructions,
        .cycles = cycles,
        .phys_footprint_bytes = after.phys_footprint_bytes,
        .phys_footprint_delta_bytes = footprint_delta,
    };
}

auto read_pmu_sample() noexcept -> std::optional<Pmu_sample>;
auto publish_pmu_counters(benchmark::State& state, Pmu_delta delta) -> void;
auto pin_performance_core() noexcept -> bool;

}
