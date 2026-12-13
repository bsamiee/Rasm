#include "bench/host.hpp"

#include <benchmark/benchmark_api.h>

#include <cstdio>
#include <cstdlib>
#include <exception>
#include <print>
#include <string_view>

#ifdef __linux__
#include <array>
#include <limits>
#include <memory>
#include <string>
#include <type_traits>
#endif

#include "bench/allocation_tracker.hpp"
#include "bench/runner.hpp"

namespace rasm::bench {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto thermal_state() noexcept -> Thermal_state { return Thermal_state::nominal; }

namespace {

auto report_failure(std::string_view message) noexcept -> int try {
    std::println(stderr, "{}", message);
    return EXIT_FAILURE;
} catch (const std::exception&) {
    return EXIT_FAILURE;
}

#ifdef __linux__
auto perf_event_paranoid() -> std::string {
    const std::unique_ptr<std::FILE, std::constant_wrapper<std::fclose>> input{std::fopen("/proc/sys/kernel/perf_event_paranoid", "r")};
    std::array<char, std::numeric_limits<int>::digits10 + 4U> level{};
    const std::string_view line = input && std::fgets(level.data(), static_cast<int>(level.size()), input.get()) != nullptr ? std::string_view{level.data()} : "absent";
    return std::string{line.substr(0U, line.find('\n'))};
}
#endif

}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char** const argv) -> int try {
    benchmark::MaybeReenterWithoutASLR(argc, argv);
#ifdef __linux__
    benchmark::AddCustomContext("perf_event_paranoid", rasm::bench::perf_event_paranoid());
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
} catch (const std::exception& error) {
    return rasm::bench::report_failure(error.what());
} catch (...) {
    return rasm::bench::report_failure("benchmark: unknown exception");
}
