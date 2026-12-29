#include <unistd.h>

#include <algorithm>
#include <array>
#include <cerrno>
#include <charconv>
#include <cstddef>
#include <cstdio>
#include <cstdlib>
#include <limits>
#include <ranges>
#include <string_view>

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto next_step() -> bool {
    std::clearerr(stdin);
    errno = 0;
    const int signal = std::getchar();
    if (signal != EOF || errno != EINTR) {
        return signal == '\n';
    }
    [[clang::musttail]] return next_step();
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    constexpr std::array names{"ada", "grace", "linus"};
    const bool paced = std::ranges::contains(std::views::counted(argv, argc), std::string_view{"--paced"});
    const auto steps = std::views::iota(0UZ) | std::views::take_while([paced](std::size_t) { return !paced || next_step(); });
    const auto report = []<typename Number>(Number number) static noexcept {
        std::array<char, std::numeric_limits<Number>::digits10 + 3> line{};
        const auto digits = std::to_chars(line.data(), line.end(), number);
        return digits && std::puts(line.data()) != EOF && std::fflush(stdout) == 0;
    };
    const auto write = [&](std::size_t value) {
        const std::size_t following = value + names.size();
        return report(following);
    };
    const bool ready = !paced || report(getpid());
    return ready && std::ranges::all_of(steps, write) ? EXIT_SUCCESS : EXIT_FAILURE;
}
