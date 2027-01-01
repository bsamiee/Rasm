#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <filesystem>
#include <functional>
#include <memory>
#include <optional>
#include <print>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFString.h>
#import <Foundation/NSDictionary.h>
#import <Foundation/NSPathUtilities.h>
#import <Foundation/NSProcessInfo.h>
#import <Foundation/NSString.h>
#include <IOKit/ps/IOPSKeys.h>
#include <IOKit/ps/IOPowerSources.h>
#include <benchmark/benchmark_api.h>
#include <libproc.h>
#include <pthread/qos.h>
#include <sys/resource.h>
#include <sys/sysctl.h>
#include <unistd.h>

#include "counters.hxx"
#include "heap.hxx"
#include "host.hxx"

#pragma weak bench_heap_recorder

extern "C" {
auto thread_selfcounts(std::uint32_t kind, void* buffer, std::size_t size) -> int;
auto proc_reset_footprint_interval(pid_t pid) -> int;
}

namespace bench {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Level_counts {
    std::uint64_t instructions;
    std::uint64_t cycles;
    std::uint64_t user_time_mach;
    std::uint64_t system_time_mach;
    std::uint64_t energy_nj;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto power_source() -> std::string_view {
    const std::unique_ptr<const void, std::constant_wrapper<CFRelease>> snapshot{IOPSCopyPowerSourcesInfo()};
    const CFStringRef providing = snapshot ? IOPSGetProvidingPowerSourceType(snapshot.get()) : nullptr;
    return providing == nullptr ? "unknown" : CFEqual(providing, CFSTR(kIOPSACPowerValue)) != 0 ? "ac" : CFEqual(providing, CFSTR(kIOPSBatteryPowerValue)) != 0 ? "battery" : "unknown";
}

auto thermal_state(NSProcessInfoThermalState state) noexcept -> std::string_view {
    switch (state) {
    case NSProcessInfoThermalStateNominal:
        return "nominal";
    case NSProcessInfoThermalStateFair:
        return "fair";
    case NSProcessInfoThermalStateSerious:
        return "serious";
    case NSProcessInfoThermalStateCritical:
        return "critical";
    }
    return "unknown";
}

auto describe_host(NSProcessInfo* process) -> void {
#ifdef BENCH_HEAP_LIBRARY
    benchmark::AddCustomContext("counting_environment", R"({"DYLD_INSERT_LIBRARIES":"@executable_path/../)" BENCH_HEAP_LIBRARY R"("})");
#endif
    benchmark::AddCustomContext("user_interactive_qos", pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0) == 0 ? "true" : "false");
    benchmark::AddCustomContext("thermal_state", std::string{thermal_state(process.thermalState)});
    benchmark::AddCustomContext("power_source", std::string{power_source()});
    benchmark::AddCustomContext("low_power_mode", process.lowPowerModeEnabled ? "true" : "false");
}

auto thread_counters() -> std::function<Counters()> {
    int levels{};
    std::size_t size = sizeof(levels);
    const bool listed = sysctlbyname("hw.nperflevels", &levels, &size, nullptr, 0U) == 0 && levels > 0;
    return [usage = std::vector<Level_counts>(listed ? static_cast<std::size_t>(levels) : 0U)](this auto&) {
        constexpr std::uint32_t time_energy_cpi_per_level = 6U;
        const bool counted = !usage.empty() && thread_selfcounts(time_energy_cpi_per_level, usage.data(), std::span{usage}.size_bytes()) == 0;
        const auto total = [&usage](std::uint64_t Level_counts::* field) { return static_cast<double>(std::ranges::fold_left(usage | std::views::transform(field), std::uint64_t{}, std::plus{})); };
        const double cycles = counted ? total(&Level_counts::cycles) : 0.0;
        return cycles > 0.0
                   ? Counters{.instructions = total(&Level_counts::instructions), .cycles = cycles, .performance_cycles = static_cast<double>(usage.front().cycles), .energy_nj = total(&Level_counts::energy_nj)}
                   : Counters{};
    };
}

}

auto footprint_bytes() noexcept -> double {
    std::array<rusage_info_t, sizeof(rusage_info_current) / sizeof(rusage_info_t)> interval{};
    return proc_pid_rusage(getpid(), RUSAGE_INFO_CURRENT, interval.data()) == 0 ? static_cast<double>(std::bit_cast<rusage_info_current>(interval).ri_interval_max_phys_footprint) : uncounted;
}

auto reset_footprint() noexcept -> bool { return proc_reset_footprint_interval(getpid()) == 0; }

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    @autoreleasepool {
        auto* const process = NSProcessInfo.processInfo;
        NSDictionary<NSString*, NSString*>* const environment = process.environment;
        NSString* const folder = environment[@"METAL_PIPELINE_SCRIPTS"];
        return bench::run(std::views::counted(argv, argc),
            {.describe = [process] { bench::describe_host(process); },
                .thermal_state = [process] { return bench::thermal_state(process.thermalState); },
                .recorder = &bench_heap_recorder == nullptr ? std::nullopt : std::optional<const bench::Heap_recorder&>{bench_heap_recorder},
                .thread_counters = bench::thread_counters,
                .pipelines =
                    {.capture_directory = folder == nil ? std::nullopt : std::optional{std::filesystem::path{folder.fileSystemRepresentation}},
                        .validation = [environment[@"MTL_SHADER_VALIDATION"] isEqualToString:@"1"]}},
            [](std::string_view message) static { std::println(stderr, "{}", message); });
    }
}
