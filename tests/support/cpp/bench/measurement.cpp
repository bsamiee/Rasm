#include "bench/measurement.hpp"

#include <benchmark/benchmark_api.h>
#include <benchmark/counter.h>
#include <benchmark/state.h>

#ifndef _WIN32
#include <dlfcn.h>
#endif

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <filesystem>
#include <format>
#include <functional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <vector>

#include "bench/host.hpp"
#include "bench/ledger.h"
#include "bench/reading.hpp"

namespace rasm::bench {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Published {
    Metric metric;
    Quantity value;
    Quantity per{Quantity::iterations};
};

struct Defect {
    bool present;
    std::string_view reason;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::string_view ceiling = R"({"budget":"ceiling"})";
constexpr std::string_view ceiling_bytes = R"({"budget":"ceiling","unit":"bytes"})";
constexpr std::string_view share = R"({"polarity":"higher","sampling":"context"})";

constexpr std::array published{
    Published{.metric = {.name = "instructions", .classification = R"({"budget":"instructions"})"}, .value = Quantity::instructions},
    Published{.metric = {.name = "cycles", .classification = "{}"}, .value = Quantity::cycles},
    Published{.metric = {.name = "energy_nj", .classification = R"({"unit":"nJ"})"}, .value = Quantity::energy_nj},
    Published{.metric = {.name = "ipc", .classification = share}, .value = Quantity::instructions, .per = Quantity::cycles},
    Published{.metric = {.name = "p_ipc", .classification = share}, .value = Quantity::performance_instructions, .per = Quantity::performance_cycles},
    Published{.metric = {.name = "p_core_ratio", .classification = share}, .value = Quantity::performance_cycles, .per = Quantity::cycles},
    Published{.metric = {.name = "branch_misses", .classification = ceiling}, .value = Quantity::branch_misses},
    Published{.metric = {.name = "cache_misses", .classification = ceiling}, .value = Quantity::cache_misses},
    Published{.metric = {.name = "alloc_count", .classification = R"({"budget":"zero-tolerance"})"}, .value = Quantity::alloc_count},
    Published{.metric = {.name = "alloc_bytes", .classification = ceiling_bytes}, .value = Quantity::alloc_bytes},
    Published{.metric = {.name = "live_bytes", .classification = R"({"budget":"zero-tolerance","unit":"bytes"})"}, .value = Quantity::live_bytes},
    Published{.metric = {.name = "lock_contention", .classification = ceiling}, .value = Quantity::lock_contention},
    Published{.metric = {.name = "objc_retain", .classification = ceiling}, .value = Quantity::objc_retain},
    Published{.metric = {.name = "objc_release", .classification = ceiling}, .value = Quantity::objc_release},
    Published{.metric = {.name = "objc_autorelease", .classification = ceiling}, .value = Quantity::objc_autorelease},
    Published{.metric = {.name = "objc_msg_send", .classification = ceiling}, .value = Quantity::objc_msg_send},
    Published{.metric = {.name = "peak_bytes", .classification = ceiling_bytes}, .value = Quantity::peak_bytes, .per = Quantity::process_share},
    Published{.metric = {.name = "footprint_bytes", .classification = ceiling_bytes}, .value = Quantity::footprint_bytes, .per = Quantity::process_share},
    Published{.metric = {.name = "resident_peak_bytes", .classification = R"({"sampling":"context","unit":"bytes"})"}, .value = Quantity::resident_peak_bytes, .per = Quantity::process_share},
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto timing_meter() -> Meter {
    const auto read = thread_meter();
    return {.start = read, .stop = read};
}

auto counting_meter(int threads) -> Meter {
    const auto read = [threads] {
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
            .with(Quantity::objc_msg_send, ledger.objc_msg_send)
            .with(Quantity::process_share, 1.0 / threads);
    };
    rasm_bench_ledger_clear();
    return {
        .start =
            [read] {
                reset_footprint();
                const auto began = read();
                rasm_bench_ledger_start();
                return began;
            },
        .stop =
            [read] {
                rasm_bench_ledger_stop();
                return read();
            },
    };
}

auto address_of(const rasm_bench_site& site) -> std::string {
    const auto address = std::bit_cast<std::uintptr_t>(site.caller);
#ifndef _WIN32
    Dl_info info{};
    const bool found = site.caller != nullptr && dladdr(site.caller, &info) != 0 && info.dli_fname != nullptr;
    return found ? std::format("{}+{:#x}", std::filesystem::path{info.dli_fname}.filename().string(), address - std::bit_cast<std::uintptr_t>(info.dli_fbase)) : std::format("{:#x}", address);
#else
    return std::format("{:#x}", address);
#endif
}

auto call_sites(double iterations) -> std::string {
    auto sites = std::views::indices(rasm_bench_site_capacity + 1UZ) | std::views::transform(rasm_bench_ledger_site) | std::views::filter([](const rasm_bench_site& site) static {
        return site.count > 0U;
    }) | std::ranges::to<std::vector>();
    std::ranges::sort(sites, std::greater{}, &rasm_bench_site::bytes);
    return std::format("{:n:s}", sites | std::views::transform([iterations](const rasm_bench_site& site) {
        return std::format("{} {:g} allocations {:g} bytes", address_of(site), static_cast<double>(site.count) / iterations, static_cast<double>(site.bytes) / iterations);
    }));
}

}

// --- [SERVICES] ------------------------------------------------------------------------

constinit Process Measurement::process{};

Measurement::Measurement(benchmark::State& state)
    : state_{state},
      counting_{process.counting && state.thread_index() == 0},
      meter_{counting_ ? counting_meter(state.threads()) : timing_meter()},
      thermal_{thermal_state()},
      overhead_{Reading::none()},
      total_{Reading::none()} {
    const auto first = meter_.start();
    overhead_ = overhead_.after(first, meter_.stop(), Reading::none()).with(Quantity::iterations, 0.0);
    resume();
}

auto Measurement::resume() -> void { began_ = meter_.start().with(Quantity::iterations, static_cast<double>(state_.iterations())); }

auto Measurement::pause() -> void { total_ = total_.after(began_, meter_.stop().with(Quantity::iterations, static_cast<double>(state_.iterations())), overhead_); }

auto Measurement::publish() -> void {
    constexpr double settled_cycles = 100'000.0;
    constexpr double minimum_performance_share = 0.98;
    pause();
    const auto value_of = [this](const Published& row) { return total_[row.value] / total_[row.per]; };
    std::ranges::for_each(published | std::views::filter([&](const Published& row) { return std::isfinite(value_of(row)); }),
        [&](const Published& row) { state_.counters[std::string{row.metric.name}] = benchmark::Counter{value_of(row), benchmark::Counter::kAvgThreads}; });
    const std::array defects{
        Defect{
            .present = state_.threads() == 1 && total_[Quantity::cycles] > settled_cycles && total_[Quantity::performance_cycles] < minimum_performance_share * total_[Quantity::cycles],
            .reason = "an efficiency core ran part of the loop",
        },
        Defect{.present = std::isfinite(began_[Quantity::cycles]) && !std::isfinite(total_[Quantity::cycles]), .reason = "the host stopped counting during the loop"},
        Defect{.present = !counting_ && thermal_state() != thermal_, .reason = "thermal state changed during the loop"},
    };
    const auto present = defects | std::views::filter(&Defect::present) | std::views::transform(&Defect::reason) | std::ranges::to<std::vector<std::string>>();
    std::ranges::for_each(counting_ ? std::vector{call_sites(total_[Quantity::iterations])} : present, [this](const std::string& note) { state_.SetLabel(note); });
    state_.counters["invalid"] = present.empty() ? 0.0 : 1.0;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto describe(std::string_view owner, std::span<const Metric> metrics) -> void {
    benchmark::AddCustomContext(std::format("metrics/{}", owner),
        std::format("{{{:n:s}}}", metrics | std::views::transform([](const Metric& metric) static { return std::format(R"("{}":{})", metric.name, metric.classification); })));
}

auto describe_measurement() -> void {
    auto metrics = published | std::views::transform(&Published::metric) | std::ranges::to<std::vector>();
    metrics.push_back({.name = "invalid", .classification = R"({"sampling":"context"})"});
    describe("measurement", metrics);
}

}
