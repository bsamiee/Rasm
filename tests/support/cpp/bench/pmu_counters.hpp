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
    std::uint64_t p_instructions{0U};
    std::uint64_t p_cycles{0U};
    std::uint64_t energy_nj{0U};
    std::uint64_t p_energy_nj{0U};
    std::uint64_t phys_footprint_bytes{0U};
    std::uint64_t interval_max_phys_footprint_bytes{0U};
    std::uint64_t lifetime_max_phys_footprint_bytes{0U};
    std::uint64_t pkg_idle_wakeups{0U};
    std::uint64_t version{0U};

    constexpr auto operator==(const Pmu_sample&) const noexcept -> bool = default;
};

struct Pmu_delta {
    std::uint64_t instructions{0U};
    std::uint64_t cycles{0U};
    std::uint64_t p_instructions{0U};
    std::uint64_t p_cycles{0U};
    std::uint64_t energy_nj{0U};
    std::uint64_t p_energy_nj{0U};
    std::uint64_t phys_footprint_bytes{0U};
    std::uint64_t interval_max_phys_footprint_bytes{0U};
    std::uint64_t lifetime_max_phys_footprint_bytes{0U};
    std::uint64_t pkg_idle_wakeups{0U};
    std::int64_t phys_footprint_delta_bytes{0};
    std::uint64_t version{0U};

    constexpr auto ipc() const noexcept -> double { return cycles > 0U ? static_cast<double>(instructions) / static_cast<double>(cycles) : 0.0; }

    constexpr auto p_ipc() const noexcept -> double { return p_cycles > 0U ? static_cast<double>(p_instructions) / static_cast<double>(p_cycles) : 0.0; }

    constexpr auto pcore_ratio() const noexcept -> double { return version >= 6U && instructions > 0U ? static_cast<double>(p_instructions) / static_cast<double>(instructions) : 1.0; }

    constexpr auto e_instructions() const noexcept -> std::uint64_t { return instructions >= p_instructions ? instructions - p_instructions : 0U; }

    constexpr auto e_cycles() const noexcept -> std::uint64_t { return cycles >= p_cycles ? cycles - p_cycles : 0U; }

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
    benchmark::Counter* p_instructions_{nullptr};
    benchmark::Counter* p_cycles_{nullptr};
    benchmark::Counter* e_instructions_{nullptr};
    benchmark::Counter* pcore_ratio_{nullptr};
    benchmark::Counter* energy_nj_{nullptr};
    benchmark::Counter* p_energy_nj_{nullptr};
    benchmark::Counter* phys_footprint_{nullptr};
    benchmark::Counter* interval_max_phys_footprint_{nullptr};
    benchmark::Counter* idle_wakeups_{nullptr};
    Pmu_sample start_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto pmu_delta(Pmu_sample before, Pmu_sample after) noexcept -> Pmu_delta {
    const auto diff = [](std::uint64_t end_value, std::uint64_t start_value) static noexcept -> std::uint64_t { return end_value >= start_value ? end_value - start_value : 0U; };
    constexpr auto max_signed = static_cast<std::uint64_t>(std::numeric_limits<std::int64_t>::max());
    const std::int64_t footprint_delta = after.phys_footprint_bytes >= before.phys_footprint_bytes
                                             ? static_cast<std::int64_t>(std::ranges::min(after.phys_footprint_bytes - before.phys_footprint_bytes, max_signed))
                                             : -static_cast<std::int64_t>(std::ranges::min(before.phys_footprint_bytes - after.phys_footprint_bytes, max_signed));
    return Pmu_delta{
        .instructions = diff(after.instructions, before.instructions),
        .cycles = diff(after.cycles, before.cycles),
        .p_instructions = diff(after.p_instructions, before.p_instructions),
        .p_cycles = diff(after.p_cycles, before.p_cycles),
        .energy_nj = diff(after.energy_nj, before.energy_nj),
        .p_energy_nj = diff(after.p_energy_nj, before.p_energy_nj),
        .phys_footprint_bytes = after.phys_footprint_bytes,
        .interval_max_phys_footprint_bytes = after.interval_max_phys_footprint_bytes,
        .lifetime_max_phys_footprint_bytes = after.lifetime_max_phys_footprint_bytes,
        .pkg_idle_wakeups = diff(after.pkg_idle_wakeups, before.pkg_idle_wakeups),
        .phys_footprint_delta_bytes = footprint_delta,
        .version = std::ranges::min(before.version, after.version),
    };
}

auto read_pmu_sample() noexcept -> std::optional<Pmu_sample>;
auto publish_pmu_counters(benchmark::State& state, Pmu_delta delta) -> void;
auto pin_performance_core() noexcept -> bool;

}
