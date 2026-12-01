#include <unistd.h>

#include <algorithm>
#include <cstddef>
#include <iostream>
#include <span>
#include <string>
#include <string_view>
#include <vector>

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::string_view paced_flag = "--paced";

// --- [COMPOSITION] ---------------------------------------------------------------------

int main(int argc, char** argv) {
    const std::vector<std::string> names{"ada", "grace", "linus"};
    const std::span arguments(argv, static_cast<std::size_t>(argc));
    const bool paced = std::ranges::contains(arguments, paced_flag);
    if (paced) {
        std::cout << getpid() << std::endl;
    }
    std::string line;
    for (std::size_t value = 0; !paced || std::getline(std::cin, line); ++value) {
        const std::size_t following = value + names.size();
        std::cout << following << std::endl;
    }
    return 0;
}
