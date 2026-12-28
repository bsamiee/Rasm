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

#include "counters.hpp"
#include "heap.hpp"
#include "host.hpp"

namespace bench {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto describe_host() -> void {
    SYSTEM_POWER_STATUS power{};
    const bool read = GetSystemPowerStatus(&power) != 0;
    benchmark::AddCustomContext("counting_environment", R"({"BENCH_COUNTING":"1"})");
    benchmark::AddCustomContext("power_source", !read ? "unknown" : power.ACLineStatus == 1U ? "ac" : power.ACLineStatus == 0U ? "battery" : "unknown");
    benchmark::AddCustomContext("low_power_mode", read && power.SystemStatusFlag == 1U ? "true" : "false");
}

}

auto thread_counters() -> std::function<Counters()> {
    return [] static {
        ULONG64 cycles{};
        return QueryThreadCycleTime(GetCurrentThread(), &cycles) != 0 ? Counters{.cycles = static_cast<double>(cycles)} : Counters{};
    };
}

auto process_memory() noexcept -> Counters {
    PROCESS_MEMORY_COUNTERS held{};
    return GetProcessMemoryInfo(GetCurrentProcess(), &held, sizeof(held)) != 0
               ? Counters{.footprint_bytes = static_cast<double>(held.PagefileUsage), .resident_peak_bytes = static_cast<double>(held.PeakWorkingSetSize)}
               : Counters{};
}

auto reset_footprint() noexcept -> bool { return true; }

auto heap_recorder() noexcept -> std::optional<const Heap_recorder&> {
    return GetEnvironmentVariableA("BENCH_COUNTING", nullptr, 0U) == 0U ? std::nullopt : std::optional<const Heap_recorder&>{bench_heap_recorder};
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    return bench::run(std::views::counted(argv, argc), {.describe = bench::describe_host}, [](std::string_view message) static { std::println(stderr, "{}", message); });
}
