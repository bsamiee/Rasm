#include <algorithm>
#include <cstdint>
#include <fstream>
#include <iterator>
#include <limits>
#include <string>

#include "bytes.hpp"

namespace graphics::emulation {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto available_memory() -> std::uint64_t {
    std::ifstream file{"/proc/meminfo"};
    const auto found = std::find(std::istream_iterator<std::string>{file}, std::istream_iterator<std::string>{}, "MemAvailable:");
    std::uint64_t kibibytes{};
    return found != std::istream_iterator<std::string>{} && file >> kibibytes ? kibibytes << 10U : std::numeric_limits<std::uint64_t>::max();
}

}
