#include "bench/host.hpp"

#include <benchmark/benchmark_api.h>

#include <cstdlib>
#include <fstream>
#include <string>
#include <tuple>

#include "bench/allocation_tracker.hpp"
#include "bench/runner.hpp"

namespace rasm::bench {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto thermal_state() noexcept -> Thermal_state { return Thermal_state::nominal; }

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    benchmark::MaybeReenterWithoutASLR(argc, argv);
    std::string paranoid{"absent"};
    std::ifstream{"/proc/sys/kernel/perf_event_paranoid"} >> paranoid;
    benchmark::AddCustomContext("perf_event_paranoid", paranoid);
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
