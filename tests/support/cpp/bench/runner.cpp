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
#include <ranges>
#include <span>
#include <string_view>

#include "bench/host.hpp"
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

}

// --- [COMPOSITION] ---------------------------------------------------------------------

// A second process of the same executable counts, as hooks on every allocation, message, and lock would slow the one that times
auto run(std::span<char*> arguments) noexcept -> int {
    return boundary(
        [arguments] {
            const std::string_view library{RASM_BENCH_COUNTING_VALUE};
            auto count = static_cast<int>(arguments.size());
            benchmark::MaybeReenterWithoutASLR(count, arguments.data());
            const char* const inserted = std::getenv(RASM_BENCH_COUNTING_VARIABLE);
            Measurement::process = {.counting = !library.empty() && inserted != nullptr && inserted == library, .now = &std::chrono::steady_clock::now};
            prepare_host();
            describe_measurement();
            benchmark::AddCustomContext("compiler", __VERSION__);
            benchmark::AddCustomContext("counting_environment", std::format("{{{:n:s}}}", std::views::single(library) | std::views::filter(std::not_fn(&std::string_view::empty)) | std::views::transform([](std::string_view path) static { return std::format(R"("{}":"{}")", RASM_BENCH_COUNTING_VARIABLE, path); })));
            register_benchmarks();
            benchmark::Initialize(&count, arguments.data());
            const bool accepted = !benchmark::ReportUnrecognizedArguments(count, arguments.data()) && benchmark::RunSpecifiedBenchmarks() > 0U;
            benchmark::Shutdown();
            return accepted ? EXIT_SUCCESS : EXIT_FAILURE;
        },
        report);
}

}
