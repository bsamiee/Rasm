#include "bench/host.hpp"

#include <CoreFoundation/CoreFoundation.h>
#import <Foundation/NSProcessInfo.h>
#include <IOKit/ps/IOPSKeys.h>
#include <IOKit/ps/IOPowerSources.h>
#include <benchmark/benchmark_api.h>
#include <pthread/qos.h>

#include <algorithm>
#include <array>
#include <memory>
#include <string>
#include <string_view>
#include <utility>

namespace rasm::bench {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Power_row {
    CFStringRef type;
    std::string_view name;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto power_source() -> std::string_view {
    const std::array rows{
        Power_row{.type = CFSTR(kIOPSACPowerValue), .name = "ac"},
        Power_row{.type = CFSTR(kIOPSBatteryPowerValue), .name = "battery"},
    };
    const std::unique_ptr<const void, decltype([](CFTypeRef held) static noexcept { CFRelease(held); })> snapshot{IOPSCopyPowerSourcesInfo()};
    const CFStringRef providing = snapshot ? IOPSGetProvidingPowerSourceType(snapshot.get()) : nullptr;
    const auto found = std::ranges::find_if(rows, [providing](const Power_row& row) { return providing != nullptr && CFEqual(providing, row.type); });
    return found != rows.end() ? found->name : "unknown";
}

}

auto thermal_state() noexcept -> Thermal_state {
    return static_cast<Thermal_state>(std::clamp<NSInteger>(NSProcessInfo.processInfo.thermalState, NSProcessInfoThermalStateNominal, NSProcessInfoThermalStateCritical));
}

auto record_host_context() -> void {
    @autoreleasepool {
        benchmark::AddCustomContext("user_interactive_qos", pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0) == 0 ? "true" : "false");
        benchmark::AddCustomContext("thermal_state", std::string{thermal_names[std::to_underlying(thermal_state())]});
        benchmark::AddCustomContext("power_source", std::string{power_source()});
        benchmark::AddCustomContext("low_power_mode", NSProcessInfo.processInfo.lowPowerModeEnabled ? "true" : "false");
        benchmark::AddCustomContext("compiler", __VERSION__);
    }
}

}
