#include "bench/host.hpp"

#include <benchmark/benchmark_api.h>

#include <concepts>
#include <cstdio>
#include <cstdlib>
#include <exception>
#include <functional>
#include <print>
#include <string_view>

#ifdef __linux__
#include <algorithm>
#include <array>
#include <limits>
#include <memory>
#include <string>
#endif

#include "bench/allocation_tracker.hpp"
#include "bench/runner.hpp"

namespace rasm::bench {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto thermal_state() noexcept -> Thermal_state { return Thermal_state::nominal; }

namespace {

template <std::invocable Operation, std::invocable<std::string_view> Failure>
auto boundary(Operation run, Failure fail) noexcept -> int try {
    return std::invoke(run);
} catch (const std::exception& error) {
    return fail(error.what());
} catch (...) {
    return fail("benchmark: unknown exception");
}

auto report_failure(std::string_view message) noexcept -> int {
    return boundary(
        [message] {
            std::println(stderr, "{}", message);
            return EXIT_FAILURE;
        },
        [](std::string_view) noexcept { return EXIT_FAILURE; });
}

#ifdef __linux__
auto perf_event_paranoid() -> std::string {
    const std::unique_ptr<std::FILE, std::constant_wrapper<std::fclose>> input{std::fopen("/proc/sys/kernel/perf_event_paranoid", "r")};
    std::array<char, std::numeric_limits<int>::digits10 + 3U> level{};
    std::ranges::generate(level, [&] {
        const int byte = input && std::feof(input.get()) == 0 && std::ferror(input.get()) == 0 ? std::fgetc(input.get()) : EOF;
        return byte == EOF ? '\n' : static_cast<char>(byte);
    });
    return level.front() == '\n' ? "absent" : std::string{level.begin(), std::ranges::find(level, '\n')};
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
