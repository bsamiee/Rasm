#include "geometry_kernel.hpp"

#include <algorithm>
#include <expected>
#include <optional>

// --- [OPERATIONS] ----------------------------------------------------------------------

extern "C" auto TL_Begin() -> int;
extern "C" auto TL_End() -> int;

namespace test {

auto Geometry_kernel::open() -> std::expected<Geometry_kernel, int> {
    const int status = TL_Begin();
    return status == 0 ? std::expected<Geometry_kernel, int>{Geometry_kernel{}} : std::unexpected{status};
}

auto Geometry_kernel::release() noexcept -> void {
    const int status = TL_End();
    const auto failure = status == 0 ? std::nullopt : std::optional{status};
    std::ranges::for_each(failure, [](int) static noexcept { __builtin_verbose_trap("Rhino geometry kernel", "TL_End failed"); });
}

}
