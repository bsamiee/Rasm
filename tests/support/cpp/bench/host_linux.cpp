#include <benchmark/benchmark_api.h>
#include <sys/resource.h>

#include <cstdio>
#include <fstream>
#include <ios>
#include <ostream>
#include <print>
#include <ranges>
#include <string_view>

#include "counters.hpp"
#include "host.hpp"

namespace bench {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto footprint_bytes() noexcept -> double {
    rusage usage{};
    return getrusage(RUSAGE_SELF, &usage) == 0 ? 1024.0 * static_cast<double>(usage.ru_maxrss) : uncounted;
}

auto reset_footprint() noexcept -> bool { return static_cast<bool>(std::ofstream{"/proc/self/clear_refs"} << '5' << std::flush); }

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    constexpr auto describe = [] static {
#ifdef BENCH_HEAP_LIBRARY
        benchmark::AddCustomContext("counting_environment", R"({"LD_PRELOAD":"$ORIGIN/../)" BENCH_HEAP_LIBRARY R"("})");
#endif
    };
    return bench::run(std::views::counted(argv, argc), {.describe = describe}, [](std::string_view message) static { std::println(stderr, "{}", message); });
}
