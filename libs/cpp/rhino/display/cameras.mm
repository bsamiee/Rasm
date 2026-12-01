#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <span>
#include <utility>

#include "rhino/display/display.h"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/interop.hpp"

namespace rasm::rhino::display {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Pairs {
    std::span<const RasmRhinoScreenPoint> screen;
    std::span<const RasmRhinoPoint> world;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto pairs_of(std::span<const RasmRhinoScreenPoint> screen, std::span<const RasmRhinoPoint> world) noexcept -> std::expected<Pairs, Refusal> {
    return screen.size() < 6UZ || !std::in_range<int>(screen.size()) ? std::unexpected{Refusal::Outside} : std::expected<Pairs, Refusal>{Pairs{.screen = screen, .world = world}};
}

auto view_of(std::uint32_t serial) noexcept -> std::expected<std::reference_wrapper<CRhinoView>, Refusal> {
    CRhinoView* const view = CRhinoView::FromRuntimeSerialNumber(serial);
    return view == nullptr ? std::unexpected{Refusal::Missing} : std::expected<std::reference_wrapper<CRhinoView>, Refusal>{*view};
}

auto camera_of(CRhinoView& view, const Pairs& pairs) -> std::expected<ON_Viewport, Refusal> {
    const auto screen = simple_array_of(pairs.screen, [](const RasmRhinoScreenPoint& point) { return POINT{.x = point.x, .y = point.y}; });
    const auto world = simple_array_of(pairs.world, [](const RasmRhinoPoint& point) { return std::bit_cast<ON_3dPoint>(point); });
    ON_3dmView matched;
    return RhinoPerspectiveMatch(&view, screen, world, matched) ? std::expected<ON_Viewport, Refusal>{matched.m_vp} : std::unexpected{Refusal::Declined};
}

auto match_perspective(std::uint32_t serial, const Pairs& pairs, ON_Viewport& viewport) -> std::expected<void, Refusal> {
    return view_of(serial).and_then([&pairs](CRhinoView& view) { return camera_of(view, pairs); }).transform([&viewport](const ON_Viewport& camera) { viewport = camera; });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus
rasm_rhino_display_perspective_match(uint32_t view, const RasmRhinoScreenPoint* _Nullable screen, const RasmRhinoPoint* _Nullable world, size_t count, void* _Nonnull viewport) noexcept {
    return status_of(elements_of(screen, count)
                         .and_then([world, count](std::span<const RasmRhinoScreenPoint> screen_points) {
                             return elements_of(world, count).and_then([screen_points](std::span<const RasmRhinoPoint> world_points) { return pairs_of(screen_points, world_points); });
                         })
                         .and_then([view, viewport](const Pairs& pairs) { return match_perspective(view, pairs, *static_cast<ON_Viewport*>(viewport)); }));
}

}
