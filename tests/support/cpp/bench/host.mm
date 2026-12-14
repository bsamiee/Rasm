#include "bench/host.hpp"

#include <CoreFoundation/CoreFoundation.h>
#import <Foundation/NSProcessInfo.h>
#include <IOKit/ps/IOPSKeys.h>
#include <IOKit/ps/IOPowerSources.h>
#include <benchmark/benchmark_api.h>
#include <magic_enum/magic_enum.hpp>
#include <pthread/qos.h>

#include <algorithm>
#include <memory>
#include <string>
#include <string_view>

#include "bench/allocation_tracker.hpp"

namespace rasm::bench {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Process {
    static inline NSProcessInfo* __unsafe_unretained info{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto power_source() -> std::string_view {
    const std::unique_ptr<const void, decltype([](CFTypeRef held) static noexcept { CFRelease(held); })> snapshot{IOPSCopyPowerSourcesInfo()};
    const CFStringRef providing = snapshot ? IOPSGetProvidingPowerSourceType(snapshot.get()) : nullptr;
    return providing == nullptr ? "unknown" : CFEqual(providing, CFSTR(kIOPSACPowerValue)) != 0 ? "ac" : CFEqual(providing, CFSTR(kIOPSBatteryPowerValue)) != 0 ? "battery" : "unknown";
}

}

auto thermal_state() noexcept -> Thermal_state { return static_cast<Thermal_state>(std::clamp(Process::info.thermalState, NSProcessInfoThermalStateNominal, NSProcessInfoThermalStateCritical)); }

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    @autoreleasepool {
        benchmark::MaybeReenterWithoutASLR(argc, argv);
        rasm::bench::Process::info = NSProcessInfo.processInfo;
        benchmark::AddCustomContext("user_interactive_qos", pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0) == 0 ? "true" : "false");
        benchmark::AddCustomContext("thermal_state", std::string{magic_enum::enum_name(rasm::bench::thermal_state())});
        benchmark::AddCustomContext("power_source", std::string{rasm::bench::power_source()});
        benchmark::AddCustomContext("low_power_mode", rasm::bench::Process::info.lowPowerModeEnabled ? "true" : "false");
        benchmark::AddCustomContext("compiler", __VERSION__);
        return rasm::bench::Allocation_tracker::run(argc, argv);
    }
}
