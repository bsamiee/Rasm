#define NOMINMAX 1
#include <windows.h>

#include <cstdint>
#include <limits>

#include "bytes.hxx"

namespace graphics::emulation {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto available_memory() -> std::uint64_t {
    MEMORYSTATUSEX status{};
    status.dwLength = sizeof(status);
    return GlobalMemoryStatusEx(&status) != 0 ? status.ullAvailPhys : std::numeric_limits<std::uint64_t>::max();
}

}
