#include <rasm/rhino/display.h>

#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "../scripting/handles.hpp"
#include "../scripting/interop.hpp"

// --- [MODELS] --------------------------------------------------------------------------

namespace rasm::rhino {

namespace {

struct Pairs {
    std::span<const RasmRhinoScreenPoint> screen;
    std::span<const RasmRhinoPoint> world;
};

}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace rasm::rhino {

namespace {

#pragma clang unsafe_buffer_usage begin
auto screen_points_of(const RasmRhinoScreenPoint* _Nullable points, std::size_t count) noexcept -> std::span<const RasmRhinoScreenPoint> { return {points, count}; }
#pragma clang unsafe_buffer_usage end

#pragma clang unsafe_buffer_usage begin
auto world_points_of(const RasmRhinoPoint* _Nullable points, std::size_t count) noexcept -> std::span<const RasmRhinoPoint> { return {points, count}; }
#pragma clang unsafe_buffer_usage end

auto pairs_of(const RasmRhinoScreenPoint* _Nullable screen, const RasmRhinoPoint* _Nullable world, std::size_t count) noexcept -> std::expected<Pairs, Refusal> {
    return count != 0 && (screen == nullptr || world == nullptr) ? std::unexpected{Refusal::Invalid}
           : !std::in_range<int>(count)                          ? std::unexpected{Refusal::Outside}
                                                                 : std::expected<Pairs, Refusal>{Pairs{.screen = screen_points_of(screen, count), .world = world_points_of(world, count)}};
}

template <typename Element, typename Face, std::invocable<const Face&> Convert>
auto simple_array_of(std::span<const Face> elements, Convert convert) -> ON_SimpleArray<Element> {
    const auto converted = elements | std::views::transform(convert) | std::ranges::to<std::vector<Element>>();
    ON_SimpleArray<Element> array{converted.size()};
    array.Append(static_cast<int>(converted.size()), converted.data());
    return array;
}

auto view_of(std::uint32_t serial) noexcept -> std::expected<std::reference_wrapper<CRhinoView>, Refusal> {
    CRhinoView* const view = CRhinoView::FromRuntimeSerialNumber(serial);
    return view == nullptr ? std::unexpected{Refusal::Missing} : std::expected<std::reference_wrapper<CRhinoView>, Refusal>{*view};
}

auto camera_of(CRhinoView& view, const Pairs& pairs) -> std::expected<ON_Viewport, Refusal> {
    const auto screen = simple_array_of<POINT>(pairs.screen, [](const RasmRhinoScreenPoint& point) { return POINT{.x = point.x, .y = point.y}; });
    const auto world = simple_array_of<ON_3dPoint>(pairs.world, [](const RasmRhinoPoint& point) { return std::bit_cast<ON_3dPoint>(point); });
    ON_3dmView matched;
    return RhinoPerspectiveMatch(&view, screen, world, matched) ? std::expected<ON_Viewport, Refusal>{matched.m_vp} : std::unexpected{Refusal::Declined};
}

auto match_perspective(std::uint32_t serial, const Pairs& pairs, ON_Viewport& viewport) -> std::expected<void, Refusal> {
    return view_of(serial).and_then([&pairs](CRhinoView& view) { return camera_of(view, pairs); }).transform([&viewport](const ON_Viewport& camera) { viewport = camera; });
}

}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

RasmRhinoStatus
rasm_rhino_display_perspective_match(uint32_t view, const RasmRhinoScreenPoint* _Nullable screen, const RasmRhinoPoint* _Nullable world, size_t count, void* _Nonnull viewport) noexcept {
    return rasm::rhino::status_of(rasm::rhino::pairs_of(screen, world, count).and_then([view, viewport](const rasm::rhino::Pairs& pairs) {
        return rasm::rhino::match_perspective(view, pairs, *static_cast<ON_Viewport*>(viewport));
    }));
}
