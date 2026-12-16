#include <CoreFoundation/CoreFoundation.h>
#import <Foundation/NSProcessInfo.h>
#include <IOKit/ps/IOPSKeys.h>
#include <IOKit/ps/IOPowerSources.h>
#include <benchmark/benchmark_api.h>
#include <libproc.h>
#include <magic_enum/magic_enum.hpp>
#include <pthread/qos.h>
#include <sys/resource.h>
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
#include <string>
#include <string_view>

#include "bench/host.hpp"

// --- [LINKAGE] -------------------------------------------------------------------------

extern "C" {
auto thread_selfcounts(int type, void* buffer, std::size_t size) -> int;
auto proc_reset_footprint_interval(pid_t pid) -> int;
}

namespace bench {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Host {
    static NSProcessInfo* process;
};

constinit NSProcessInfo* Host::process;

struct Thermal_row {
    NSProcessInfoThermalState state;
    Thermal thermal;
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

auto thermal_state() noexcept -> std::optional<Thermal> {
    constexpr std::array rows{
        Thermal_row{.state = NSProcessInfoThermalStateNominal, .thermal = Thermal::nominal},
        Thermal_row{.state = NSProcessInfoThermalStateFair, .thermal = Thermal::fair},
        Thermal_row{.state = NSProcessInfoThermalStateSerious, .thermal = Thermal::serious},
        Thermal_row{.state = NSProcessInfoThermalStateCritical, .thermal = Thermal::critical}
    };
    const auto* const row = std::ranges::find(rows, Host::process.thermalState, &Thermal_row::state);
    return row == rows.end() ? std::nullopt : std::optional{row->thermal};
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
    benchmark::AddCustomContext("thermal_state", std::string{thermal_state().transform(magic_enum::enum_name<Thermal>).value_or("unknown")});
    benchmark::AddCustomContext("power_source", std::string{power_source()});
    benchmark::AddCustomContext("low_power_mode", Host::process.lowPowerModeEnabled ? "true" : "false");
}

auto reset_footprint() noexcept -> bool { return proc_reset_footprint_interval(getpid()) == 0; }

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
        bench::Host::process = NSProcessInfo.processInfo;
        return bench::run(std::views::counted(argv, argc), [](std::string_view message) static { std::println(stderr, "{}", message); });
    }
}
