#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <span>
#include <vector>

#include "rhino/display/display.h"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::display {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto match_perspective(std::uint32_t serial, std::span<const RasmRhinoPointPair> pairs) -> std::expected<ON_Viewport, Refusal> {
    return decode_each(pairs, [](const RasmRhinoPointPair& pair) { return point_of(pair.world); })
        .and_then([serial, pairs](const std::vector<ON_3dPoint>& world) -> std::expected<ON_Viewport, Refusal> {
            CRhinoView* const view = CRhinoView::FromRuntimeSerialNumber(serial);
            if (view == nullptr) {
                return std::unexpected{Refusal::Missing};
            }
            const auto screen = simple_array_of(pairs, [](const RasmRhinoPointPair& pair) { return POINT{.x = pair.screen.x, .y = pair.screen.y}; });
            ON_3dmView matched;
            return RhinoPerspectiveMatch(view, screen, simple_array_of(world), matched) ? std::expected<ON_Viewport, Refusal>{matched.m_vp} : std::unexpected{Refusal::Declined};
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_display_perspective_match(uint32_t view, const RasmRhinoPointPair* _Nullable pairs, size_t count, void* _Nonnull viewport) noexcept {
    return status_of(
        elements_of(pairs, count).and_then(std::bind_front(match_perspective, view)).transform([viewport](const ON_Viewport& matched) { *static_cast<ON_Viewport*>(viewport) = matched; }));
}

}
