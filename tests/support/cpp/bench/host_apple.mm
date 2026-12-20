#include <CoreFoundation/CoreFoundation.h>
#import <Foundation/NSProcessInfo.h>
#include <IOKit/ps/IOPSKeys.h>
#include <IOKit/ps/IOPowerSources.h>
#include <benchmark/benchmark_api.h>
#include <libproc.h>
#include <magic_enum/magic_enum.hpp>
#include <pthread/qos.h>
#include <sys/resource.h>
#include <sys/sysctl.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <cstdio>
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

#include "bench/host.hpp"

// --- [LINKAGE] -------------------------------------------------------------------------

extern "C" {
auto thread_selfcounts(std::uint32_t kind, void* buffer, std::size_t size) -> int;
auto proc_reset_footprint_interval(pid_t pid) -> int;
}

namespace bench {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Level_counts {
    std::uint64_t instructions{};
    std::uint64_t cycles{};
    std::uint64_t user_time_mach{};
    std::uint64_t system_time_mach{};
    std::uint64_t energy_nj{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto power_source() -> std::string_view {
    const std::unique_ptr<const void, std::constant_wrapper<CFRelease>> snapshot{IOPSCopyPowerSourcesInfo()};
    const CFStringRef providing = snapshot ? IOPSGetProvidingPowerSourceType(snapshot.get()) : nullptr;
    return providing == nullptr ? "unknown" : CFEqual(providing, CFSTR(kIOPSACPowerValue)) != 0 ? "ac" : CFEqual(providing, CFSTR(kIOPSBatteryPowerValue)) != 0 ? "battery" : "unknown";
}

auto thermal_state(NSProcessInfoThermalState state) noexcept -> std::optional<Thermal> {
    switch (state) {
    case NSProcessInfoThermalStateNominal:
        return Thermal::nominal;
    case NSProcessInfoThermalStateFair:
        return Thermal::fair;
    case NSProcessInfoThermalStateSerious:
        return Thermal::serious;
    case NSProcessInfoThermalStateCritical:
        return Thermal::critical;
    }
    return std::nullopt;
}

auto prepare_host(NSProcessInfo* process) -> void {
    benchmark::AddCustomContext("user_interactive_qos", pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0) == 0 ? "true" : "false");
    benchmark::AddCustomContext("thermal_state", std::string{thermal_state(process.thermalState).transform(magic_enum::enum_name<Thermal>).value_or("unknown")});
    benchmark::AddCustomContext("power_source", std::string{power_source()});
    benchmark::AddCustomContext("low_power_mode", process.lowPowerModeEnabled ? "true" : "false");
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto thread_meter() -> std::function<Reading()> {
    int levels{};
    std::size_t size = sizeof(levels);
    const auto count = sysctlbyname("hw.nperflevels", &levels, &size, nullptr, 0U) == 0 && size == sizeof(levels) && levels > 0 ? static_cast<std::size_t>(levels) : 0U;
    return [usage = std::vector<Level_counts>(count)](this auto&) {
        constexpr std::uint32_t time_energy_cpi_per_level = 6U;
        const auto measured = [&] {
            const auto total = std::ranges::fold_left(usage, Level_counts{}, [](const Level_counts& sum, const Level_counts& level) static {
                return Level_counts{.instructions = sum.instructions + level.instructions, .cycles = sum.cycles + level.cycles, .energy_nj = sum.energy_nj + level.energy_nj};
            });
            return total.cycles == 0U ? Reading{}
                                      : Reading{}
                                            .with(Quantity::instructions, static_cast<double>(total.instructions))
                                            .with(Quantity::cycles, static_cast<double>(total.cycles))
                                            .with(Quantity::performance_instructions, static_cast<double>(usage.front().instructions))
                                            .with(Quantity::performance_cycles, static_cast<double>(usage.front().cycles))
                                            .with(Quantity::energy_nj, static_cast<double>(total.energy_nj));
        };
        return usage.empty() || thread_selfcounts(time_energy_cpi_per_level, usage.data(), std::span{usage}.size_bytes()) != 0 ? Reading{} : measured();
    };
}

auto reset_footprint() noexcept -> bool { return proc_reset_footprint_interval(getpid()) == 0; }

auto footprint() noexcept -> Reading {
    std::array<rusage_info_t, sizeof(rusage_info_current) / sizeof(rusage_info_t)> interval{};
    const auto physical = proc_pid_rusage(getpid(), RUSAGE_INFO_CURRENT, interval.data()) == 0
                              ? Reading{}.with(Quantity::footprint_bytes, static_cast<double>(std::bit_cast<rusage_info_current>(interval).ri_interval_max_phys_footprint))
                              : Reading{};
    rusage usage{};
    return getrusage(RUSAGE_SELF, &usage) == 0 ? physical.with(Quantity::resident_peak_bytes, static_cast<double>(usage.ru_maxrss)) : physical;
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    @autoreleasepool {
        auto* const process = NSProcessInfo.processInfo;
        return bench::run(std::views::counted(argv, argc),
            {.prepare = [process] { bench::prepare_host(process); }, .thermal = [process] { return bench::thermal_state(process.thermalState); }},
            [](std::string_view message) static { std::println(stderr, "{}", message); });
    }
}
