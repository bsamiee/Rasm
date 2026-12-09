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

auto match_perspective(std::uint32_t serial, const std::vector<ON_3dPoint>& world, std::span<const rasm_rhino_screen_point> screen) -> std::expected<ON_Viewport, Refusal> {
    return require(screen.size() >= 6U, Refusal::out_of_range)
        .and_then([serial] { return present(CRhinoView::FromRuntimeSerialNumber(serial), Refusal::missing); })
        .and_then([&world, screen](CRhinoView& view) -> std::expected<ON_Viewport, Refusal> {
            ON_3dmView matched;
            const auto pixels = simple_array_of(screen, [](const rasm_rhino_screen_point& point) { return POINT{.x = point.x, .y = point.y}; });
            return RhinoPerspectiveMatch(&view, pixels, simple_array_of(world), matched) ? std::expected<ON_Viewport, Refusal>{matched.m_vp} : std::unexpected{Refusal::declined};
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status
rasm_rhino_display_perspective_match(uint32_t view, const rasm_rhino_point* _Nullable world, const rasm_rhino_screen_point* _Nullable screen, size_t count, void* viewport) noexcept {
    return status_of(build_from(std::bind_front(match_perspective, view), elements_of(world, count).and_then(points_of), elements_of(screen, count)).transform([viewport](const ON_Viewport& matched) {
        *static_cast<ON_Viewport*>(viewport) = matched;
    }));
}

}
