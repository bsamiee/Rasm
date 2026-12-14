#include "bench/runner.hpp"

#include <benchmark/benchmark_api.h>

#include <chrono>
#include <concepts>
#include <cstdio>
#include <cstdlib>
#include <exception>
#include <format>
#include <functional>
#include <print>
#include <span>
#include <string_view>

#include "bench/host.hpp"
#include "bench/ledger.h"
#include "bench/measurement.hpp"

namespace rasm::bench {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::invocable Work, std::invocable<std::string_view> Failure>
auto boundary(Work work, Failure fail) noexcept -> int try {
    return std::invoke(work);
} catch (const std::exception& error) {
    return fail(error.what());
} catch (...) {
    return fail("benchmark: unknown exception");
}

auto report(std::string_view message) noexcept -> int {
    return boundary(
        [message] {
            std::println(stderr, "{}", message);
            return EXIT_FAILURE;
        },
        [](std::string_view) static noexcept { return EXIT_FAILURE; });
}

auto role_of(std::string_view library) -> Process {
    library.empty() ? void() : benchmark::AddCustomContext("counting_environment", std::format(R"({{"{}":"{}"}})", RASM_BENCH_COUNTING_VARIABLE, library));
    return {.counting = !library.empty() && rasm_bench_ledger_hooked(), .now = &std::chrono::steady_clock::now};
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto run(std::span<char*> arguments) noexcept -> int {
    return boundary(
        [arguments] {
            auto count = static_cast<int>(arguments.size());
            benchmark::MaybeReenterWithoutASLR(count, arguments.data());
            Measurement::process = role_of(RASM_BENCH_COUNTING_VALUE);
            prepare_host();
            describe_measurement();
            benchmark::AddCustomContext("compiler", __VERSION__);
            register_benchmarks();
            benchmark::Initialize(&count, arguments.data());
            const bool accepted = !benchmark::ReportUnrecognizedArguments(count, arguments.data()) && benchmark::RunSpecifiedBenchmarks() > 0U;
            benchmark::Shutdown();
            return accepted ? EXIT_SUCCESS : EXIT_FAILURE;
        },
        report);
}

}
