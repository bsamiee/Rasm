#include <cstddef>
#include <cstdint>
#include <expected>
#include <span>
#include <vector>

#include "rhino/display/display.h"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::display {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::size_t perspective_pairs = 6U;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto match_perspective(std::uint32_t serial, const std::vector<ON_3dPoint>& world, std::span<const RasmRhinoScreenPoint> screen) -> std::expected<ON_Viewport, Refusal> {
    return require(screen.size() >= perspective_pairs, Refusal::Outside)
        .and_then([serial] { return present(CRhinoView::FromRuntimeSerialNumber(serial), Refusal::Missing); })
        .and_then([&world, screen](CRhinoView& view) -> std::expected<ON_Viewport, Refusal> {
            ON_3dmView matched;
            const auto pixels = simple_array_of(screen, [](const RasmRhinoScreenPoint& point) { return POINT{.x = point.x, .y = point.y}; });
            return RhinoPerspectiveMatch(&view, pixels, simple_array_of(world), matched) ? std::expected<ON_Viewport, Refusal>{matched.m_vp} : std::unexpected{Refusal::Declined};
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus
rasm_rhino_display_perspective_match(uint32_t view, const RasmRhinoPoint* _Nullable world, const RasmRhinoScreenPoint* _Nullable screen, size_t count, void* _Nonnull viewport) noexcept {
    return status_of(elements_of(world, count)
                         .and_then(points_of)
                         .and_then([view, screen, count](const std::vector<ON_3dPoint>& points) {
                             return elements_of(screen, count).and_then([view, &points](std::span<const RasmRhinoScreenPoint> pixels) { return match_perspective(view, points, pixels); });
                         })
                         .transform([viewport](const ON_Viewport& matched) { *static_cast<ON_Viewport*>(viewport) = matched; }));
}

}
