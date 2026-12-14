#include <CoreFoundation/CoreFoundation.h>
#import <Foundation/NSProcessInfo.h>
#include <IOKit/ps/IOPSKeys.h>
#include <IOKit/ps/IOPowerSources.h>
#include <benchmark/benchmark_api.h>
#include <libproc.h>
#include <pthread/qos.h>
#include <sys/resource.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <memory>
#include <ranges>
#include <string>
#include <string_view>

#include "bench/host.hpp"
#include "bench/reading.hpp"
#include "bench/runner.hpp"

// --- [LINKAGE] -------------------------------------------------------------------------

extern "C" {
auto thread_selfcounts(int type, void* buffer, std::size_t size) -> int;
auto proc_reset_footprint_interval(pid_t pid) -> int;
}

namespace rasm::bench {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Process_info {
    static inline NSProcessInfo* __unsafe_unretained shared{};
};

struct Level_counts {
    std::uint64_t instructions;
    std::uint64_t cycles;
    std::uint64_t user_time_mach;
    std::uint64_t system_time_mach;
    std::uint64_t energy_nj;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto power_source() -> std::string_view {
    const std::unique_ptr<const void, decltype([](CFTypeRef held) static noexcept { CFRelease(held); })> snapshot{IOPSCopyPowerSourcesInfo()};
    const CFStringRef providing = snapshot ? IOPSGetProvidingPowerSourceType(snapshot.get()) : nullptr;
    return providing == nullptr ? "unknown" : CFEqual(providing, CFSTR(kIOPSACPowerValue)) != 0 ? "ac" : CFEqual(providing, CFSTR(kIOPSBatteryPowerValue)) != 0 ? "battery" : "unknown";
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto thermal_state() noexcept -> std::string_view {
    struct Row {
        NSProcessInfoThermalState state;
        std::string_view name;
    };

    constexpr std::array rows{
        Row{.state = NSProcessInfoThermalStateNominal, .name = "nominal"},
        Row{.state = NSProcessInfoThermalStateFair, .name = "fair"},
        Row{.state = NSProcessInfoThermalStateSerious, .name = "serious"},
        Row{.state = NSProcessInfoThermalStateCritical, .name = "critical"},
    };
    const auto* const row = std::ranges::find(rows, Process_info::shared.thermalState, &Row::state);
    return row == rows.end() ? "unknown" : row->name;
}

auto thread_meter() -> std::function<Reading()> {
    return [] static {
        constexpr int time_energy_cpi_per_level = 6;
        std::array<Level_counts, 8> levels{};
        const bool read = thread_selfcounts(time_energy_cpi_per_level, levels.data(), sizeof(levels)) == 0;
        const auto total = [&levels](auto member) { return static_cast<double>(std::ranges::fold_left(levels | std::views::transform(member), std::uint64_t{}, std::plus{})); };
        const double cycles = total(&Level_counts::cycles);
        return read && cycles > 0.0 ? Reading{}
                                          .with(Quantity::instructions, total(&Level_counts::instructions))
                                          .with(Quantity::cycles, cycles)
                                          .with(Quantity::performance_instructions, static_cast<double>(levels.front().instructions))
                                          .with(Quantity::performance_cycles, static_cast<double>(levels.front().cycles))
                                          .with(Quantity::energy_nj, total(&Level_counts::energy_nj))
                                    : Reading{};
    };
}

auto prepare_host() -> void {
    benchmark::AddCustomContext("user_interactive_qos", pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0) == 0 ? "true" : "false");
    benchmark::AddCustomContext("thermal_state", std::string{thermal_state()});
    benchmark::AddCustomContext("power_source", std::string{power_source()});
    benchmark::AddCustomContext("low_power_mode", Process_info::shared.lowPowerModeEnabled ? "true" : "false");
}

auto reset_footprint() noexcept -> void { static_cast<void>(proc_reset_footprint_interval(getpid())); }

auto footprint() noexcept -> Reading {
    std::array<rusage_info_t, sizeof(rusage_info_v6) / sizeof(rusage_info_t)> interval{};
    rusage usage{};
    const bool measured = proc_pid_rusage(getpid(), RUSAGE_INFO_V6, interval.data()) == 0 && getrusage(RUSAGE_SELF, &usage) == 0;
    return measured ? Reading{}
                          .with(Quantity::footprint_bytes, static_cast<double>(std::bit_cast<rusage_info_v6>(interval).ri_interval_max_phys_footprint))
                          .with(Quantity::resident_peak_bytes, static_cast<double>(usage.ru_maxrss))
                    : Reading{};
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    @autoreleasepool {
        rasm::bench::Process_info::shared = NSProcessInfo.processInfo;
        return rasm::bench::run(std::views::counted(argv, argc));
    }
}
