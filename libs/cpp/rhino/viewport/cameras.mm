#include "rhino/viewport/cameras.h"

#include <algorithm>
#include <bit>
#include <cstdint>
#include <expected>
#include <functional>
#include <span>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::viewport {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto world_points_of(std::span<const rasm_rhino_point> world) -> std::expected<ON_SimpleArray<ON_3dPoint>, values::Rhino_error> {
    constexpr auto decoded = [](const rasm_rhino_point& point) static { return std::bit_cast<ON_3dPoint>(point); };
    return values::require(std::ranges::all_of(world, &ON_3dPoint::IsValid, decoded), values::Rhino_error::invalid).and_then([&] { return values::simple_array_of(world, decoded); });
}

auto match_perspective(std::uint32_t serial, std::span<const rasm_rhino_point> world, std::span<const rasm_rhino_screen_point> screen) -> std::expected<ON_Viewport, values::Rhino_error> {
    return values::require(screen.size() >= 6U, values::Rhino_error::out_of_range).and_then([&] {
        return values::build_from(
            [](CRhinoView& view, const ON_SimpleArray<POINT>& pixels, const ON_SimpleArray<ON_3dPoint>& points) static -> std::expected<ON_Viewport, values::Rhino_error> {
                ON_3dmView matched;
                return values::require(RhinoPerspectiveMatch(&view, pixels, points, matched), values::Rhino_error::declined).transform([&] { return matched.m_vp; });
            },
            values::view_of(serial),
            values::simple_array_of(screen, [](const rasm_rhino_screen_point& point) static { return POINT{.x = point.x, .y = point.y}; }),
            world_points_of(world));
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_perspective_match(uint32_t view, const rasm_rhino_point* world, const rasm_rhino_screen_point* screen, size_t count, void* viewport) noexcept {
    return values::boundary(
        [=](ON_Viewport& target) {
            return values::build_from(std::bind_front(match_perspective, view), values::elements_of(world, count), values::elements_of(screen, count)).transform([&target](const ON_Viewport& matched) {
                target = matched;
            });
        },
        values::borrowed(static_cast<ON_Viewport*>(viewport)));
}

}
