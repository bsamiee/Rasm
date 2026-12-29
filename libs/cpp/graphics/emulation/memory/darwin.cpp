#include <mach/host_info.h>
#include <mach/kern_return.h>
#include <mach/mach_host.h>
#include <mach/mach_init.h>
#include <mach/message.h>
#include <mach/vm_page_size.h>
#include <mach/vm_statistics.h>

#include <array>
#include <bit>
#include <cstdint>
#include <limits>
#include <type_traits>

#include "bytes.hxx"

namespace graphics::emulation {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto available_memory() -> std::uint64_t {
    vm_statistics64_data_t pages{};
    mach_msg_type_number_t words = HOST_VM_INFO64_COUNT;
    const auto read = host_statistics64(mach_host_self(), HOST_VM_INFO64, reinterpret_cast<host_info64_t>(&pages), &words);
    const auto unused = std::uint64_t{pages.free_count} + pages.inactive_count + pages.purgeable_count;
    return read == KERN_SUCCESS ? unused * vm_kernel_page_size : std::numeric_limits<std::uint64_t>::max();
}

}
