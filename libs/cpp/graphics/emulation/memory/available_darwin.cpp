#include <array>
#include <bit>
#include <cstdint>
#include <limits>
#include <type_traits>

#include <mach/host_info.h>
#include <mach/kern_return.h>
#include <mach/mach_host.h>
#include <mach/mach_init.h>
#include <mach/message.h>
#include <mach/vm_page_size.h>
#include <mach/vm_statistics.h>

#include "bytes.hxx"

namespace graphics::emulation {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto available_memory() -> std::uint64_t {
    std::array<std::remove_pointer_t<host_info64_t>, HOST_VM_INFO64_COUNT> info{};
    mach_msg_type_number_t words{info.size()};
    const auto read = host_statistics64(mach_host_self(), HOST_VM_INFO64, info.data(), &words);
    const auto pages = std::bit_cast<vm_statistics64_data_t>(info);
    const auto unused = std::uint64_t{pages.free_count} + pages.inactive_count + pages.purgeable_count;
    return read == KERN_SUCCESS ? unused * vm_kernel_page_size : std::numeric_limits<std::uint64_t>::max();
}

}
