#define PSAPI_VERSION 2
#include <cstdio>
#include <functional>
#include <optional>
#include <print>
#include <ranges>
#include <string_view>

#include <benchmark/benchmark_api.h>
#include <psapi.h>
#include <windows.h>

#include "counters.hxx"
#include "heap.hxx"
#include "host.hxx"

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

auto thread_counters() -> std::function<Counters()> {
    return [] static {
        ULONG64 cycles{};
        return QueryThreadCycleTime(GetCurrentThread(), &cycles) != 0 ? Counters{.cycles = static_cast<double>(cycles)} : Counters{};
    };
}

}

auto footprint_bytes() noexcept -> double {
    PROCESS_MEMORY_COUNTERS held{};
    return GetProcessMemoryInfo(GetCurrentProcess(), &held, sizeof(held)) != 0 ? static_cast<double>(held.PagefileUsage) : uncounted;
}

auto reset_footprint() noexcept -> bool { return true; }

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    const bool counts = GetEnvironmentVariableA("BENCH_COUNTING", nullptr, 0U) != 0U;
    return bench::run(std::views::counted(argv, argc),
        {.describe = bench::describe_host, .recorder = counts ? std::optional<const bench::Heap_recorder&>{bench_heap_recorder} : std::nullopt, .thread_counters = bench::thread_counters},
        [](std::string_view message) static { std::println(stderr, "{}", message); });
}
