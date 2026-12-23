#include <unistd.h>

#include <algorithm>
#include <array>
#include <cerrno>
#include <charconv>
#include <concepts>
#include <cstddef>
#include <cstdio>
#include <cstdlib>
#include <limits>
#include <ranges>
#include <string_view>

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::integral Number>
auto written(Number number) noexcept -> bool {
    std::array<char, std::numeric_limits<Number>::digits10 + 2> digits{};
    const std::to_chars_result result = std::to_chars(digits.data(), digits.end(), number);
    const auto size = static_cast<std::size_t>(result.ptr - digits.data());
    return result && std::fwrite(digits.data(), 1, size, stdout) == size && std::putchar('\n') != EOF && std::fflush(stdout) == 0;
}

auto next_step() -> bool {
    std::clearerr(stdin);
    errno = 0;
    const int signal = std::getchar();
    return signal == '\n' || (signal == EOF && errno == EINTR && next_step());
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    constexpr std::array names{"ada", "grace", "linus"};
    const bool paced = std::ranges::contains(std::views::counted(argv, argc), std::string_view{"--paced"});
    const auto steps = std::views::iota(0UZ) | std::views::take_while([paced](std::size_t) { return !paced || next_step(); });
    const auto write = [&](std::size_t value) {
        const std::size_t following = value + names.size();
        return written(following); // @breakpoint
    };
    const bool ready = !paced || written(getpid());
    return ready && std::ranges::all_of(steps, write) ? EXIT_SUCCESS : EXIT_FAILURE;
}
