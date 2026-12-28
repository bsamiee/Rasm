#include "geometry_kernel.hpp"

#include <os/log.h>

#include <algorithm>
#include <cstddef>
#include <expected>
#include <optional>

#include "rhino/values/callbacks.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Kernel_lifetime {
    rhino::values::Unfair_lock gate;
    mutable std::size_t leases{};
};

constinit const Kernel_lifetime lifetime{};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

extern "C" auto TL_Begin() -> int;
extern "C" auto TL_End() -> int;

namespace test {

auto Geometry_kernel::open() -> std::expected<Geometry_kernel, int> {
    return lifetime.gate.run([] static -> std::expected<Geometry_kernel, int> {
        const int status = lifetime.leases == 0U ? TL_Begin() : 0;
        const auto started = status == 0 ? std::expected<void, int>{} : std::unexpected{status};
        return started.transform([] static noexcept {
            ++lifetime.leases;
            return Geometry_kernel{};
        });
    });
}

auto Geometry_kernel::release() noexcept -> void {
    const auto failure = lifetime.gate.run([] static noexcept {
        const int status = --lifetime.leases == 0U ? TL_End() : 0;
        return status == 0 ? std::nullopt : std::optional{status};
    });
    std::ranges::for_each(failure, [](int status) static {
        os_log_fault(OS_LOG_DEFAULT, "TL_End returned %d", status);
        __builtin_verbose_trap("Rhino geometry kernel", "TL_End failed");
    });
}

}
