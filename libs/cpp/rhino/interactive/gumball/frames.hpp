#pragma once

#include <algorithm>
#include <concepts>
#include <cstddef>
#include <expected>
#include <functional>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <vector>

#include "rhino/interactive/gumball/frames.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/records.h"

namespace rhino::interactive::gumball {

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr std::size_t compass = gb_mode_uvn_extraordinary - gb_mode_uvn_east;

inline constexpr std::tuple scales{
    &CRhinoGumballFrame::SetScaleFromLight,
    &CRhinoGumballFrame::SetScaleFromHatch,
    &CRhinoGumballFrame::SetScaleFromCurve,
    &CRhinoGumballFrame::SetScaleFromAnnotation,
    &CRhinoGumballFrame::SetScaleFromClippingPlane,
    &CRhinoGumballFrame::SetScaleFromBrepObject,
    &CRhinoGumballFrame::SetScaleFromSubDObject,
    &CRhinoGumballFrame::SetScaleFromExtrusionObject,
    &CRhinoGumballFrame::SetScaleFromMeshObject,
    &CRhinoGumballFrame::SetScaleFromMorphControlObject
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto encode(const CRhinoGumballFrame& frame) -> rasm_rhino_gumball_frame;

auto frame_of(const rasm_rhino_gumball_frame& requested, std::span<const rasm_rhino_vector> directions) -> std::expected<CRhinoGumballFrame, values::Rhino_error>;

auto box_in(const ON_Plane& plane, const std::vector<std::reference_wrapper<const CRhinoObject>>& objects) -> ON_BoundingBox;

template <typename Kind, typename... Tolerance>
auto set_scale_by(CRhinoGumballFrame& frame, const CRhinoObject& object, double tolerance, bool (CRhinoGumballFrame::*set)(const ON_Plane&, const Kind&, Tolerance...)) -> bool {
    const ON_Object* const held = std::derived_from<Kind, CRhinoObject> ? static_cast<const ON_Object*>(&object) : object.Geometry();
    const Kind* const kind = Kind::Cast(held);
    return kind != nullptr && (frame.*set)(ON_Plane{frame.m_plane}, *kind, static_cast<Tolerance>(tolerance)...);
}

auto set_scale(CRhinoGumballFrame& frame, const std::vector<std::reference_wrapper<const CRhinoObject>>& objects, double tolerance, std::invocable<const ON_Plane&> auto measure) -> void {
    const bool needed = frame.m_scale_grip_distance.IsZero() && !objects.empty();
    const bool measured = needed && objects.size() == 1U && std::apply([&](auto... set) { return (... || set_scale_by(frame, objects.front(), tolerance, set)); }, scales);
    const auto unmeasured = [&] { return needed && !measured ? std::optional{measure(frame.m_plane)} : std::nullopt; };
    std::ranges::for_each(unmeasured(), [&frame](const ON_BoundingBox& box) { return frame.SetScaleFromBoundingBox(ON_Plane{frame.m_plane}, box); });
}

auto objects_of(const CRhinoDoc& document, std::span<const rasm_rhino_uuid> ids) -> std::expected<std::vector<std::reference_wrapper<const CRhinoObject>>, values::Rhino_error>;

}
