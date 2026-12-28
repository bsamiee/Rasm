#include "geometry_kernel.hpp"

#include <algorithm>
#include <expected>
#include <optional>

#include "background.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

extern "C" auto TL_Begin() -> int;
extern "C" auto TL_End() -> int;

namespace test {

auto claim_rhino() -> bool {
    [[clang::no_destroy]] static const bool claimed = background_claim("Rhinoceros");
    return claimed;
}

auto Geometry_kernel::open() -> std::expected<Geometry_kernel, int> {
    const int status = claim_rhino() ? TL_Begin() : -1;
    return status == 0 ? std::expected<Geometry_kernel, int>{Geometry_kernel{}} : std::unexpected{status};
}

auto Geometry_kernel::release() noexcept -> void {
    const auto end = [] static noexcept {
        const int status = TL_End();
        return status == 0 ? std::nullopt : std::optional{status};
    };
    std::ranges::for_each(end(), [](int) static noexcept { __builtin_verbose_trap("Rhino geometry kernel", "TL_End failed"); });
}

}
