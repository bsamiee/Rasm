#include "bench/host.hpp"

#include <CoreFoundation/CoreFoundation.h>
#import <Foundation/NSProcessInfo.h>
#include <IOKit/ps/IOPSKeys.h>
#include <IOKit/ps/IOPowerSources.h>
#include <benchmark/benchmark_api.h>
#include <pthread/qos.h>

#include <algorithm>
#include <cstdlib>
#include <memory>
#include <string>
#include <string_view>
#include <tuple>
#include <utility>

#include "bench/allocation_tracker.hpp"
#include "bench/runner.hpp"

namespace rasm::bench {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Process {
    inline static NSProcessInfo* __unsafe_unretained info{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto power_source() -> std::string_view {
    const std::unique_ptr<const void, decltype([](CFTypeRef held) static noexcept { CFRelease(held); })> snapshot{IOPSCopyPowerSourcesInfo()};
    const CFStringRef providing = snapshot ? IOPSGetProvidingPowerSourceType(snapshot.get()) : nullptr;
    return providing == nullptr                               ? "unknown"
           : CFEqual(providing, CFSTR(kIOPSACPowerValue)) != 0      ? "ac"
           : CFEqual(providing, CFSTR(kIOPSBatteryPowerValue)) != 0 ? "battery"
                                                              : "unknown";
}

}

auto thermal_state() noexcept -> Thermal_state {
    return static_cast<Thermal_state>(std::clamp<NSInteger>(Process::info.thermalState, NSProcessInfoThermalStateNominal, NSProcessInfoThermalStateCritical));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    @autoreleasepool {
        benchmark::MaybeReenterWithoutASLR(argc, argv);
        rasm::bench::Process::info = NSProcessInfo.processInfo;
        benchmark::AddCustomContext("user_interactive_qos", pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0) == 0 ? "true" : "false");
        benchmark::AddCustomContext("thermal_state", std::string{rasm::bench::thermal_names[std::to_underlying(rasm::bench::thermal_state())]});
        benchmark::AddCustomContext("power_source", std::string{rasm::bench::power_source()});
        benchmark::AddCustomContext("low_power_mode", rasm::bench::Process::info.lowPowerModeEnabled ? "true" : "false");
        benchmark::AddCustomContext("compiler", __VERSION__);
        const rasm::bench::Allocation_tracker allocations{};
        rasm::bench::register_benchmarks();
        benchmark::Initialize(&argc, argv);
        const bool valid = !benchmark::ReportUnrecognizedArguments(argc, argv);
        if (valid) {
            std::ignore = benchmark::RunSpecifiedBenchmarks();
        }
        benchmark::Shutdown();
        return valid ? EXIT_SUCCESS : EXIT_FAILURE;
    }
}
