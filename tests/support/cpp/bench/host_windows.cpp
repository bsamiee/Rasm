#define PSAPI_VERSION 2
#include <benchmark/benchmark_api.h>
#include <psapi.h>
#include <windows.h>

#include <cstdio>
#include <functional>
#include <optional>
#include <print>
#include <ranges>
#include <string_view>

#include "bench/host.hpp"
#include "bench/reading.hpp"
#include "bench/runner.hpp"

namespace rasm::bench {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto prepare_host() -> void {
    SYSTEM_POWER_STATUS power{};
    const bool read = GetSystemPowerStatus(&power) != 0;
    benchmark::AddCustomContext("power_source", !read ? "unknown" : power.ACLineStatus == 1U ? "ac" : power.ACLineStatus == 0U ? "battery" : "unknown");
    benchmark::AddCustomContext("low_power_mode", read && power.SystemStatusFlag == 1U ? "true" : "false");
}

auto thermal_state() noexcept -> std::optional<Thermal> { return std::nullopt; }

auto thread_meter() -> std::function<Reading()> {
    return [] static {
        ULONG64 cycles{};
        return QueryThreadCycleTime(GetCurrentThread(), &cycles) != 0 ? Reading{}.with(Quantity::cycles, static_cast<double>(cycles)) : Reading{};
    };
}

auto reset_footprint() noexcept -> bool { return true; }

auto footprint() noexcept -> Reading {
    PROCESS_MEMORY_COUNTERS counters{};
    return GetProcessMemoryInfo(GetCurrentProcess(), &counters, sizeof(counters)) != 0
               ? Reading{}.with(Quantity::footprint_bytes, static_cast<double>(counters.PagefileUsage)).with(Quantity::resident_peak_bytes, static_cast<double>(counters.PeakWorkingSetSize))
               : Reading{};
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    return rasm::bench::run(std::views::counted(argv, argc), [](std::string_view message) static { std::println(stderr, "{}", message); });
}
