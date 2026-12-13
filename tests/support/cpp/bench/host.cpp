#include "bench/host.hpp"

#include <benchmark/benchmark_api.h>

#include <fstream>
#include <string>

namespace rasm::bench {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto thermal_state() noexcept -> Thermal_state { return Thermal_state::nominal; }

auto record_host_context() -> void {
    std::string paranoid{"absent"};
    std::ifstream{"/proc/sys/kernel/perf_event_paranoid"} >> paranoid;
    benchmark::AddCustomContext("perf_event_paranoid", paranoid);
    benchmark::AddCustomContext("compiler", __VERSION__);
}

}
