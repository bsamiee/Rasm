#include "bench/host.hpp"

#include <benchmark/benchmark_api.h>

#include <concepts>
#include <cstdio>
#include <cstdlib>
#include <exception>
#include <functional>
#include <print>

#ifdef __linux__
#include <cstddef>
#include <memory>
#include <string>
#include <string_view>
#endif

#include "bench/allocation_tracker.hpp"
#include "bench/runner.hpp"

namespace rasm::bench {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto thermal_state() noexcept -> Thermal_state { return Thermal_state::nominal; }

namespace {

template <std::invocable Operation, std::invocable<const char*> Failure>
auto boundary(Operation run, Failure fail) noexcept -> int try {
    return std::invoke(run);
} catch (const std::exception& error) {
    return fail(error.what());
} catch (...) {
    return fail("benchmark: unknown exception");
}

auto report_failure(const char* const message) noexcept -> int {
    return boundary(
        [message] {
            std::println(stderr, "{}", message);
            return EXIT_FAILURE;
        },
        [](const char*) noexcept { return EXIT_FAILURE; });
}

#ifdef __linux__
auto perf_event_paranoid() -> std::string {
    const std::unique_ptr<std::FILE, std::constant_wrapper<std::fclose>> input{std::fopen("/proc/sys/kernel/perf_event_paranoid", "r")};
    std::unique_ptr<char, std::constant_wrapper<std::free>> data;
    std::size_t capacity{};
    const auto length = input ? ::getline(std::out_ptr(data), &capacity, input.get()) : -1;
    const std::string_view line = length > 0 ? data.get() : "absent";
    return std::string{line.substr(0U, line.find('\n'))};
}
#endif

}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    return rasm::bench::boundary(
        [&] {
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
        },
        rasm::bench::report_failure);
}
