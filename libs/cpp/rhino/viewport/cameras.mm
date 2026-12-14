#include <algorithm>
#include <bit>
#include <cstdint>
#include <expected>
#include <functional>
#include <span>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/status.hpp"
#include "rhino/viewport/display.h"

namespace rasm::rhino::viewport {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto world_points_of(std::span<const rasm_rhino_point> world) -> std::expected<ON_SimpleArray<ON_3dPoint>, Refusal> {
    constexpr auto decoded = [](const rasm_rhino_point& point) static { return std::bit_cast<ON_3dPoint>(point); };
    return require(std::ranges::all_of(world, &ON_3dPoint::IsValid, decoded), Refusal::invalid).and_then([&] { return simple_array_of(world, decoded); });
}

auto match_perspective(std::uint32_t serial, std::span<const rasm_rhino_point> world, std::span<const rasm_rhino_screen_point> screen) -> std::expected<ON_Viewport, Refusal> {
    return require(screen.size() >= 6U, Refusal::out_of_range).and_then([&] {
        return build_from(
            [](CRhinoView& view, const ON_SimpleArray<POINT>& pixels, const ON_SimpleArray<ON_3dPoint>& points) static -> std::expected<ON_Viewport, Refusal> {
                ON_3dmView matched;
                return require(RhinoPerspectiveMatch(&view, pixels, points, matched), Refusal::declined).transform([&] { return matched.m_vp; });
            },
            view_of(serial),
            simple_array_of(screen, [](const rasm_rhino_screen_point& point) static { return POINT{.x = point.x, .y = point.y}; }),
            world_points_of(world));
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_display_perspective_match(
    uint32_t view, const rasm_rhino_point* _Nullable world, const rasm_rhino_screen_point* _Nullable screen, size_t count, void* viewport) noexcept {
    return boundary(
        [=](ON_Viewport& target) {
            return build_from(std::bind_front(match_perspective, view), elements_of(world, count), elements_of(screen, count)).transform([&target](const ON_Viewport& matched) { target = matched; });
        },
        borrowed(static_cast<ON_Viewport*>(viewport)));
}

}
