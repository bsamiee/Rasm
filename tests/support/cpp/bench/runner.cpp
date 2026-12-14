#include "bench/runner.hpp"

#include <benchmark/benchmark_api.h>
#include <glaze/exceptions/json_exceptions.hpp>

#include <array>
#include <concepts>
#include <cstdlib>
#include <exception>
#include <functional>
#include <map>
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

auto counting_environment() -> std::string {
    constexpr std::array variables{std::pair<std::string_view, std::string_view>{RASM_BENCH_COUNTING_VARIABLE, RASM_BENCH_COUNTING_VALUE}};
    const auto held = variables | std::views::filter([](const auto& variable) static { return !variable.second.empty(); }) | std::ranges::to<std::map>();
    return glz::ex::write_json(held);
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto run(std::span<char*> arguments, const std::function<void(std::string_view)>& report) noexcept -> int {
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
        [&report](std::string_view message) noexcept {
            return boundary(
                [&] {
                    report(message);
                    return EXIT_FAILURE;
                },
                [](std::string_view) static noexcept { return EXIT_FAILURE; });
        });
}

}
