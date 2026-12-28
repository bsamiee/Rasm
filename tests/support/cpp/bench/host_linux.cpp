#include <benchmark/benchmark_api.h>
#include <sys/resource.h>

#include <cstdio>
#include <memory>
#include <print>
#include <ranges>
#include <string_view>
#include <utility>

#include "counters.hpp"
#include "host.hpp"

namespace bench {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto footprint_bytes() noexcept -> double {
    rusage usage{};
    return getrusage(RUSAGE_SELF, &usage) == 0 ? 1024.0 * static_cast<double>(usage.ru_maxrss) : uncounted;
}

auto reset_footprint() noexcept -> bool {
    std::unique_ptr<std::FILE, std::constant_wrapper<std::fclose>> file{std::fopen("/proc/self/clear_refs", "w")};
    return file != nullptr && std::fputc('5', file.get()) != EOF && std::fclose(file.release()) == 0;
}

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
