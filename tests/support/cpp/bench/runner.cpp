#include "bench/runner.hpp"

#include <benchmark/benchmark_api.h>
#include <glaze/json/write.hpp>

#include <array>
#include <concepts>
#include <cstdio>
#include <cstdlib>
#include <exception>
#include <functional>
#include <map>
#include <print>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>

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

auto counting_environment() -> std::string {
    constexpr std::array variables{std::pair<std::string_view, std::string_view>{RASM_BENCH_COUNTING_VARIABLE, RASM_BENCH_COUNTING_VALUE}};
    const auto held = variables | std::views::filter([](const auto& variable) static { return !variable.second.empty(); }) | std::ranges::to<std::map>();
    return glz::write_json(held).value();
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto run(std::span<char*> arguments) noexcept -> int {
    return boundary(
        [arguments] {
            auto count = static_cast<int>(arguments.size());
            benchmark::MaybeReenterWithoutASLR(count, arguments.data());
            benchmark::AddCustomContext("counting_environment", counting_environment());
            benchmark::AddCustomContext("counting", rasm_bench_ledger_hooked() ? "true" : "false");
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
