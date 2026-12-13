#include "bench/pmu_counters.hpp"

#include <benchmark/state.h>

#ifdef __APPLE__
#include <benchmark/counter.h>
#include <libproc.h>
#include <pthread/qos.h>
#include <sys/qos.h>
#include <sys/resource.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#endif

#include "bench/allocation_tracker.hpp"
#include "bench/oracle.hpp"

namespace rasm::bench {

#ifdef __APPLE__
namespace {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Merge : std::uint8_t {
    sum,
    last,
    maximum,
};

// --- [MODELS] --------------------------------------------------------------------------

struct Metric {
    const char* name;
    std::uint64_t rusage_info_v6::* field;
    Merge merge{Merge::sum};
    benchmark::Counter::Flags flags{benchmark::Counter::kAvgIterations};
    benchmark::Counter::OneK scale{benchmark::Counter::kIs1000};
};

struct Ratio {
    const char* name;
    std::uint64_t rusage_info_v6::* numerator;
    std::uint64_t rusage_info_v6::* denominator;
    double empty{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr std::array metrics{
    Metric{.name = "instructions_per_iter", .field = &rusage_info_v6::ri_instructions},
    Metric{.name = "cycles_per_iter", .field = &rusage_info_v6::ri_cycles},
    Metric{.name = "p_instructions_per_iter", .field = &rusage_info_v6::ri_pinstructions},
    Metric{.name = "p_cycles_per_iter", .field = &rusage_info_v6::ri_pcycles},
    Metric{.name = "energy_nj_per_iter", .field = &rusage_info_v6::ri_energy_nj},
    Metric{.name = "p_energy_nj_per_iter", .field = &rusage_info_v6::ri_penergy_nj},
    Metric{.name = "idle_wakeups", .field = &rusage_info_v6::ri_pkg_idle_wkups, .flags = benchmark::Counter::kDefaults},
    Metric{.name = "phys_footprint_bytes", .field = &rusage_info_v6::ri_phys_footprint, .merge = Merge::last, .flags = benchmark::Counter::kDefaults, .scale = benchmark::Counter::kIs1024},
    Metric{
        .name = "interval_max_phys_footprint_bytes",
        .field = &rusage_info_v6::ri_interval_max_phys_footprint,
        .merge = Merge::maximum,
        .flags = benchmark::Counter::kDefaults,
        .scale = benchmark::Counter::kIs1024,
    },
    Metric{
        .name = "lifetime_max_phys_footprint_bytes",
        .field = &rusage_info_v6::ri_lifetime_max_phys_footprint,
        .merge = Merge::maximum,
        .flags = benchmark::Counter::kDefaults,
        .scale = benchmark::Counter::kIs1024,
    },
};

constexpr Ratio pcore_ratio{.name = "pcore_ratio", .numerator = &rusage_info_v6::ri_pinstructions, .denominator = &rusage_info_v6::ri_instructions, .empty = 1.0};

constexpr std::array ratios{
    Ratio{.name = "ipc", .numerator = &rusage_info_v6::ri_instructions, .denominator = &rusage_info_v6::ri_cycles},
    Ratio{.name = "p_ipc", .numerator = &rusage_info_v6::ri_pinstructions, .denominator = &rusage_info_v6::ri_pcycles},
    pcore_ratio,
};

auto delta(std::uint64_t before, std::uint64_t after) noexcept -> std::uint64_t { return after >= before ? after - before : 0U; }

auto ratio(const rusage_info_v6& sample, const Ratio& metric) noexcept -> double {
    return sample.*metric.denominator > 0U ? static_cast<double>(sample.*metric.numerator) / static_cast<double>(sample.*metric.denominator) : metric.empty;
}

auto sample(benchmark::State& state) noexcept -> std::optional<rusage_info_v6> {
    static_assert(sizeof(rusage_info_v6) % sizeof(rusage_info_t) == 0U);
    static_assert(alignof(rusage_info_v6) <= alignof(rusage_info_t));
    std::array<rusage_info_t, sizeof(rusage_info_v6) / sizeof(rusage_info_t)> buffer{};
    return proc_pid_rusage(getpid(), RUSAGE_INFO_V6, buffer.data()) == 0 ? std::optional{std::bit_cast<rusage_info_v6>(buffer)}
                                                                         : (state.SkipWithError("Unable to read process PMU counters"), std::nullopt);
}

}
#endif

// --- [SERVICES] ------------------------------------------------------------------------

#ifdef __APPLE__
Pmu_scope::Pmu_scope(benchmark::State& state)
    : state_{state}, e_instructions_{&state.counters["e_instructions_per_iter"]}, footprint_delta_{&state.counters["phys_footprint_delta_bytes"]} {
    counters_.reserve(metrics.size() + ratios.size());
    std::ranges::for_each(metrics, [&](const Metric& metric) { counters_.push_back(&state.counters[metric.name]); });
    std::ranges::for_each(ratios, [&](const Ratio& metric) { counters_.push_back(&state.counters[metric.name]); });
    begin_allocation_window();
    resume();
}
#else
Pmu_scope::Pmu_scope(benchmark::State&) { begin_allocation_window(); }
#endif

auto Pmu_scope::pause() noexcept -> void {
#ifdef __APPLE__
    const auto before = std::exchange(start_, std::nullopt);
    const auto after = before && !state_.skipped() ? sample(state_) : std::nullopt;
    std::ranges::for_each(after, [this, &before](const rusage_info_v6& current) {
        std::ranges::for_each(metrics, [&](const Metric& metric) {
            auto& total = total_.*metric.field;
            const auto value = current.*metric.field;
            total = metric.merge == Merge::sum ? total + delta((*before).*metric.field, value) : metric.merge == Merge::last ? value : std::ranges::max(total, value);
        });
        const auto first = before->ri_phys_footprint;
        const auto last = current.ri_phys_footprint;
        constexpr auto limit = std::numeric_limits<std::int64_t>::max();
        const auto magnitude = static_cast<std::int64_t>(std::ranges::min(delta(first, last) + delta(last, first), static_cast<std::uint64_t>(limit)));
        const auto change = last >= first ? magnitude : -magnitude;
        std::int64_t sum{};
        footprint_change_ = __builtin_add_overflow(footprint_change_, change, &sum) ? (change > 0 ? limit : std::numeric_limits<std::int64_t>::min()) : sum;
    });
#endif
}

auto Pmu_scope::resume() noexcept -> void {
#ifdef __APPLE__
    if (!start_ && !state_.skipped()) {
        start_ = sample(state_);
    }
#endif
}

Pmu_scope::~Pmu_scope() noexcept {
#ifdef __APPLE__
    if (!state_.skipped() && state_.iterations() > 0) {
        pause();
    }
#endif
    end_allocation_window();
#ifdef __APPLE__
    if (!state_.skipped() && state_.iterations() > 0) {
        const std::span counters{counters_};
        std::ranges::for_each(std::views::zip(metrics, counters.first(metrics.size())), [&](auto entry) {
            const auto [metric, counter] = entry;
            *counter = benchmark::Counter{static_cast<double>(total_.*metric.field), metric.flags, metric.scale};
        });
        std::ranges::for_each(std::views::zip(ratios, counters.subspan(metrics.size())), [&](auto entry) {
            const auto [metric, counter] = entry;
            *counter = benchmark::Counter{ratio(total_, metric)};
        });
        *e_instructions_ = benchmark::Counter{static_cast<double>(delta(total_.ri_pinstructions, total_.ri_instructions)), benchmark::Counter::kAvgIterations};
        *footprint_delta_ = benchmark::Counter{static_cast<double>(footprint_change_), benchmark::Counter::kDefaults, benchmark::Counter::kIs1024};
#ifdef __aarch64__
        verify_oracle(state_, total_.ri_instructions <= 100'000U || ratio(total_, pcore_ratio) >= 0.98, "Apple Silicon E-core spillover detected (pcore_ratio < 0.98)");
#endif
    }
#endif
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto pin_performance_core() noexcept -> bool {
#ifdef __APPLE__
    return pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0) == 0;
#else
    return false;
#endif
}

}
