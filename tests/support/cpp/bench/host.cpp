#include "bench/host.hpp"

#include <benchmark/benchmark_api.h>

#include <concepts>
#include <cstdlib>
#include <exception>
#include <iostream>

#ifdef __linux__
#include <fstream>
#include <string>
#endif

#include "bench/allocation_tracker.hpp"
#include "bench/runner.hpp"

namespace rasm::bench {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto thermal_state() noexcept -> Thermal_state { return Thermal_state::nominal; }

template <std::invocable Work>
auto contain(Work work) noexcept -> int try {
    return work();
} catch (const std::exception& error) {
    std::cerr << error.what() << '\n';
    return EXIT_FAILURE;
} catch (...) {
    std::cerr << "benchmark: unknown exception\n";
    return EXIT_FAILURE;
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    return rasm::bench::contain([&argc, argv] {
        benchmark::MaybeReenterWithoutASLR(argc, argv);
#ifdef __linux__
        std::string level;
        benchmark::AddCustomContext("perf_event_paranoid", std::getline(std::ifstream{"/proc/sys/kernel/perf_event_paranoid"}, level) ? level : "absent");
#endif
        benchmark::AddCustomContext("compiler", __VERSION__);
        const rasm::bench::Allocation_tracker allocations{};
        rasm::bench::register_benchmarks();
        benchmark::Initialize(&argc, argv);
        const bool valid = !benchmark::ReportUnrecognizedArguments(argc, argv);
        if (valid) {
            benchmark::RunSpecifiedBenchmarks();
        }
        benchmark::Shutdown();
        return valid ? EXIT_SUCCESS : EXIT_FAILURE;
    });
}
