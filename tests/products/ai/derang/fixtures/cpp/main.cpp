#include <unistd.h>

#include <algorithm>
#include <array>
#include <cerrno>
#include <concepts>
#include <cstddef>
#include <cstdio>
#include <cstdlib>
#include <functional>
#include <memory>
#include <print>
#include <ranges>
#include <string_view>

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::invocable Write>
auto written(Write write) noexcept -> bool try {
    std::invoke(write);
    return std::fflush(stdout) == 0;
} catch (...) {
    return false;
}

auto read_line() -> bool {
    std::unique_ptr<char, decltype(&std::free)> line{nullptr, std::free};
    std::size_t capacity{};
    const auto read = [&] {
        std::clearerr(stdin);
        errno = 0;
        return ::getline(std::inout_ptr(line), &capacity, stdin);
    };
    auto size = read();
    while (size < 0 && errno == EINTR) {
        size = read();
    }
    return size >= 0;
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    constexpr std::array names{"ada", "grace", "linus"};
    const bool paced = std::ranges::contains(std::views::counted(argv, argc), std::string_view{"--paced"});
    const auto steps = std::views::iota(0UZ) | std::views::take_while([paced](std::size_t) { return !paced || read_line(); });
    const auto write = [&](std::size_t value) {
        const std::size_t following = value + names.size();
        return written([following] { std::println("{}", following); }); // @breakpoint
    };
    const bool ready = !paced || written([] { std::println("{}", getpid()); });
    return ready && std::ranges::all_of(steps, write) ? EXIT_SUCCESS : EXIT_FAILURE;
}
