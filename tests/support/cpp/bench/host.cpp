#include "bench/host.hpp"

#include <benchmark/benchmark_api.h>

#include <cstdlib>
#include <string>

#ifdef __linux__
#include <cstddef>
#include <cstdio>
#include <memory>
#include <string_view>
#endif

#include "bench/allocation_tracker.hpp"
#include "bench/runner.hpp"

namespace rasm::bench {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto thermal_state() noexcept -> Thermal_state { return Thermal_state::nominal; }

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    benchmark::MaybeReenterWithoutASLR(argc, argv);
#ifdef __linux__
    const std::unique_ptr<std::FILE, decltype(&std::fclose)> source{std::fopen("/proc/sys/kernel/perf_event_paranoid", "r"), std::fclose};
    std::unique_ptr<char, decltype(&std::free)> line{nullptr, std::free};
    std::size_t capacity{};
    const auto length = source ? ::getline(std::inout_ptr(line), &capacity, source.get()) : -1;
    const auto level = length > 0 ? std::string_view{line.get(), static_cast<std::size_t>(length)} : std::string_view{"absent"};
    benchmark::AddCustomContext("perf_event_paranoid", std::string{level.substr(0, level.find('\n'))});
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
}
