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
#include <fstream>
#include <optional>
#include <ranges>
#include <string>
#include <vector>
#endif

#include "bench/allocation_tracker.hpp"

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
    std::ifstream policy{"/proc/sys/kernel/perf_event_paranoid"};
    int level{};
    return policy >> level ? std::to_string(level) : "absent";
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
#ifdef BENCHMARK_HAS_LIBPFM
            char events[] = "--benchmark_perf_counters=instructions,cycles,branch-misses,cache-misses";
            auto arguments = std::views::counted(argv, argc) | std::ranges::to<std::vector>();
            const bool supplied = std::ranges::any_of(arguments, [](const char* flag) { return std::string_view{flag}.starts_with("--benchmark_perf_counters="); });
            std::ranges::for_each(supplied ? std::nullopt : std::optional{std::ranges::data(events)}, [&](char* option) { arguments.push_back(option); });
            arguments.push_back(nullptr);
            return rasm::bench::Allocation_tracker::run(static_cast<int>(arguments.size() - 1U), arguments.data());
#else
            return rasm::bench::Allocation_tracker::run(argc, argv);
#endif
        },
        rasm::bench::report_failure);
}
