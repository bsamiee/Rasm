#include <unistd.h>

#include <algorithm>
#include <cerrno>
#include <cstddef>
#include <cstdio>
#include <iostream>
#include <span>
#include <string>
#include <string_view>
#include <vector>

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::string_view paced_flag = "--paced";

// --- [OPERATIONS] ----------------------------------------------------------------------

bool read_line(std::string& line) {
    errno = 0;
    while (!std::getline(std::cin, line)) {
        if (errno != EINTR) {
            return false;
        }
        errno = 0;
        std::clearerr(stdin);
        std::cin.clear();
    }
    return true;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

int main(int argc, char** argv) {
    const std::vector<std::string> names{"ada", "grace", "linus"};
    const std::span arguments(argv, static_cast<std::size_t>(argc));
    const bool paced = std::ranges::contains(arguments, paced_flag);
    if (paced) {
        std::cout << getpid() << std::endl;
    }
    std::string line;
    for (std::size_t value = 0; !paced || read_line(line); ++value) {
        const std::size_t following = value + names.size();
        std::cout << following << std::endl;
    }
    return 0;
}
