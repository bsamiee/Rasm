#include "bench/measurement.hpp"

#include <benchmark/counter.h>
#include <benchmark/state.h>
#include <glaze/core/common.hpp>
#include <glaze/exceptions/json_exceptions.hpp>
#include <glaze/forward.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <functional>
#include <limits>
#include <optional>
#include <ranges>
#include <string>
#include <utility>
#include <vector>

#include "bench/call_sites.hpp"
#include "bench/host.hpp"
#include "bench/ledger.h"
#include "bench/metric.hpp"
#include "bench/reading.hpp"

namespace rasm::bench {
namespace {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Defect : std::uint8_t {
    efficiency_core,
    host_stopped_counting,
    thermal_change,
};

// --- [MODELS] --------------------------------------------------------------------------

struct Note {
    std::vector<Defect> defects;
    std::vector<Call_site> sites;
    std::vector<std::string> counts;

    auto states_anything() const -> bool { return !defects.empty() || !sites.empty() || !counts.empty(); }
};

}
}

// --- [CODECS] --------------------------------------------------------------------------

template <>
struct glz::meta<rasm::bench::Note> {
    static constexpr auto value = object(&rasm::bench::Note::defects, &rasm::bench::Note::sites, &rasm::bench::Note::counts);
};

template <>
struct glz::meta<rasm::bench::Defect> {
    using enum rasm::bench::Defect;
    static constexpr auto value = enumerate(efficiency_core, host_stopped_counting, thermal_change);
};

namespace rasm::bench {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Published {
    Metric metric;
    Quantity value;
    std::optional<Quantity> per{Quantity::iterations};
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array published{
    Published{.metric = {.name = "instructions", .budget = Budget::instructions}, .value = Quantity::instructions},
    Published{.metric = {.name = "cycles"}, .value = Quantity::cycles},
    Published{.metric = {.name = "energy_nj", .unit = Unit::nanojoules}, .value = Quantity::energy_nj},
    Published{.metric = {.name = "ipc", .polarity = Polarity::higher, .sampling = Sampling::context}, .value = Quantity::instructions, .per = Quantity::cycles},
    Published{
        .metric = {.name = "p_ipc", .polarity = Polarity::higher, .sampling = Sampling::context},
        .value = Quantity::performance_instructions,
        .per = Quantity::performance_cycles,
    },
    Published{.metric = {.name = "p_core_ratio", .polarity = Polarity::higher, .sampling = Sampling::context}, .value = Quantity::performance_cycles, .per = Quantity::cycles},
    Published{.metric = {.name = "branch_misses", .budget = Budget::ceiling}, .value = Quantity::branch_misses},
    Published{.metric = {.name = "cache_misses", .budget = Budget::ceiling}, .value = Quantity::cache_misses},
    Published{.metric = {.name = "alloc_count", .budget = Budget::zero_tolerance}, .value = Quantity::alloc_count},
    Published{.metric = {.name = "alloc_bytes", .budget = Budget::ceiling, .unit = Unit::bytes}, .value = Quantity::alloc_bytes},
    Published{.metric = {.name = "live_bytes", .budget = Budget::zero_tolerance, .unit = Unit::bytes}, .value = Quantity::live_bytes},
    Published{.metric = {.name = "lock_contention", .budget = Budget::ceiling}, .value = Quantity::lock_contention},
    Published{.metric = {.name = "objc_retain", .budget = Budget::ceiling}, .value = Quantity::objc_retain},
    Published{.metric = {.name = "objc_release", .budget = Budget::ceiling}, .value = Quantity::objc_release},
    Published{.metric = {.name = "objc_autorelease", .budget = Budget::ceiling}, .value = Quantity::objc_autorelease},
    Published{.metric = {.name = "objc_msg_send", .budget = Budget::ceiling}, .value = Quantity::objc_msg_send},
    Published{.metric = {.name = "peak_bytes", .budget = Budget::ceiling, .unit = Unit::bytes}, .value = Quantity::peak_bytes, .per = std::nullopt},
    Published{.metric = {.name = "footprint_bytes", .budget = Budget::ceiling, .unit = Unit::bytes}, .value = Quantity::footprint_bytes, .per = std::nullopt},
    Published{.metric = {.name = "resident_peak_bytes", .sampling = Sampling::context, .unit = Unit::bytes}, .value = Quantity::resident_peak_bytes, .per = std::nullopt},
};

constexpr std::array beside{
    Metric{.name = "invalid", .sampling = Sampling::context},
    Metric{.name = "oracle", .sampling = Sampling::context},
    Metric{.name = "wall_ns", .unit = Unit::nanoseconds},
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto ledger_reading() -> Reading {
    const auto ledger = rasm_bench_ledger_read();
    return footprint()
        .with(Quantity::alloc_count, ledger.alloc_count)
        .with(Quantity::alloc_bytes, ledger.alloc_bytes)
        .with(Quantity::live_bytes, ledger.live_bytes)
        .with(Quantity::peak_bytes, ledger.peak_bytes)
        .with(Quantity::lock_contention, ledger.lock_contention)
        .with(Quantity::objc_retain, ledger.objc_retain)
        .with(Quantity::objc_release, ledger.objc_release)
        .with(Quantity::objc_autorelease, ledger.objc_autorelease)
        .with(Quantity::objc_msg_send, ledger.objc_msg_send);
}

auto ledger_meter() -> Meter {
    rasm_bench_ledger_clear();
    return {
        .start =
            [] static {
                const auto reset = reset_footprint();
                const auto reading = ledger_reading();
                rasm_bench_ledger_start();
                return reset ? reading : reading.with(Quantity::footprint_bytes, std::numeric_limits<double>::quiet_NaN());
            },
        .stop =
            [] static {
                rasm_bench_ledger_stop();
                return ledger_reading();
            },
    };
}

auto host_meter() -> Meter {
    const auto read = thread_meter();
    return {.start = read, .stop = read};
}

auto idle_meter() -> Meter {
    const auto read = [] static { return Reading{}; };
    return {.start = read, .stop = read};
}

}

// --- [SERVICES] ------------------------------------------------------------------------

Measurement::Measurement(benchmark::State& state, std::vector<Count> counts)
    : state_{state},
      counting_{rasm_bench_ledger_hooked() && state.thread_index() == 0},
      thermal_{thermal_state()},
      counts_{counting_ ? std::move(counts) : std::vector<Count>{}},
      meter_{
          counting_                    ? ledger_meter()
          : rasm_bench_ledger_hooked() ? idle_meter()
                                       : host_meter(),
      },
      overhead_{Reading::none()},
      total_{Reading::none()},
      counts_total_(counts_.size()) {
    resume();
    pause();
    overhead_ = std::exchange(total_, Reading::none()).with(Quantity::iterations, 0.0);
    resume();
}

auto Measurement::resume() -> void {
    counts_began_ = counts_ | std::views::transform([](const Count& count) static { return count.read(); }) | std::ranges::to<std::vector>();
    began_ = meter_.start().with(Quantity::iterations, static_cast<double>(state_.iterations()));
}

auto Measurement::pause() -> void {
    const auto ended = meter_.stop().with(Quantity::iterations, static_cast<double>(state_.iterations()));
    counts_total_ = std::views::zip_transform([](std::uint64_t total, std::uint64_t began, const Count& count) static { return total + (count.read() - began); }, counts_total_, counts_began_, counts_)
                    | std::ranges::to<std::vector>();
    total_ = total_.after(began_, ended.with(Quantity::footprint_bytes, ended[Quantity::footprint_bytes] - began_[Quantity::footprint_bytes]), overhead_);
}

auto Measurement::publish() -> void {
    constexpr double settled_cycles = 100'000.0;
    constexpr double minimum_performance_share = 0.98;
    pause();
    const auto value_of = [this](const Published& row) { return total_[row.value] / row.per.transform([this](Quantity per) { return total_[per]; }).value_or(1.0); };
    std::ranges::for_each(published | std::views::filter([&](const Published& row) { return std::isfinite(value_of(row)); }),
        [&](const Published& row) { state_.counters[std::string{row.metric.name}] = benchmark::Counter{value_of(row), row.per ? benchmark::Counter::kAvgThreads : benchmark::Counter::kDefaults}; });
    std::ranges::for_each(std::views::zip(counts_, counts_total_),
        [this](const auto& row) { state_.counters[std::get<0>(row).name] = benchmark::Counter{static_cast<double>(std::get<1>(row)) / total_[Quantity::iterations], benchmark::Counter::kDefaults}; });
    const std::array defects{
        std::pair{
            state_.threads() == 1 && total_[Quantity::cycles] > settled_cycles && total_[Quantity::performance_cycles] < minimum_performance_share * total_[Quantity::cycles],
            Defect::efficiency_core,
        },
        std::pair{std::isfinite(began_[Quantity::cycles]) && !std::isfinite(total_[Quantity::cycles]), Defect::host_stopped_counting},
        std::pair{!counting_ && thermal_state() != thermal_, Defect::thermal_change},
    };
    const Note note{
        .defects = defects | std::views::filter(&std::pair<bool, Defect>::first) | std::views::values | std::ranges::to<std::vector>(),
        .sites = counting_ ? call_sites(total_[Quantity::iterations] * state_.threads()) : std::vector<Call_site>{},
        .counts = counts_ | std::views::transform(&Count::name) | std::ranges::to<std::vector>(),
    };
    state_.counters["invalid"] = note.defects.empty() ? 0.0 : 1.0;
    const auto label = note.states_anything() ? std::optional{glz::ex::write_json(note)} : std::nullopt;
    std::ranges::for_each(label, [this](const std::string& value) { state_.SetLabel(value); });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto describe_measurement() -> void { describe("measurement", std::views::concat(published | std::views::transform(&Published::metric), beside) | std::ranges::to<std::vector>()); }

}
