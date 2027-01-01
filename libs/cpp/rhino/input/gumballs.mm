#include "gumballs.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#import <AppKit/NSApplication.h>
#import <AppKit/NSEvent.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "rhino/arguments.hxx"
#include "rhino/boundary.hxx"
#include "rhino/buffers.h"
#include "rhino/enumerations.hxx"
#include "rhino/errors.h"
#include "rhino/errors.hxx"
#include "rhino/geometry.h"
#include "rhino/geometry.hxx"
#include "rhino/identities.h"
#include "rhino/identities.hxx"
#include "rhino/pixels.hxx"
#include "rhino/text.hxx"
#include "rhino/viewport/displays.hxx"
#include "rhino/widgets/interaction/drags.hxx"
#include "rhino/widgets/interaction/events.hxx"
#include "rhino/widgets/interaction/gestures.hxx"
#include "rhino/widgets/interaction/guides.hxx"
#include "rhino/widgets/interaction/pointers.hxx"
#include "rhino/widgets/lists/display_lists.h"

#include "gumballs.hxx"

using data::outcomes::all;
using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::decode_optional;
using data::outcomes::each;
using data::outcomes::filled;
using data::outcomes::present;
using data::outcomes::require;
using data::outcomes::traverse;

namespace rhino::input {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr int axes = gb_mode_translatexy - gb_mode_translatex;
constexpr std::uint32_t all_axes = (1U << static_cast<unsigned int>(axes)) - 1U;

constexpr std::tuple geometry_frames{
    std::pair{&CRhinoGumballFrame::SetFromBrepObject, &CRhinoGumballFrame::SetScaleFromBrepObject},
    std::pair{&CRhinoGumballFrame::SetFromSubDObject, &CRhinoGumballFrame::SetScaleFromSubDObject},
    std::pair{&CRhinoGumballFrame::SetFromExtrusionObject, &CRhinoGumballFrame::SetScaleFromExtrusionObject},
    std::pair{&CRhinoGumballFrame::SetFromMeshObject, &CRhinoGumballFrame::SetScaleFromMeshObject},
    std::pair{&CRhinoGumballFrame::SetFromMorphControlObject, &CRhinoGumballFrame::SetScaleFromMorphControlObject},
    std::pair{&CRhinoGumballFrame::SetFromLight, &CRhinoGumballFrame::SetScaleFromLight},
    std::pair{&CRhinoGumballFrame::SetFromHatch, &CRhinoGumballFrame::SetScaleFromHatch},
    std::pair{&CRhinoGumballFrame::SetFromExtrusion, &CRhinoGumballFrame::SetScaleFromExtrusion},
    std::pair{&CRhinoGumballFrame::SetFromClippingPlane, &CRhinoGumballFrame::SetScaleFromClippingPlane},
    std::pair{&CRhinoGumballFrame::SetFromCurve, &CRhinoGumballFrame::SetScaleFromCurve}
};

constexpr std::uint32_t uvn_controls = std::to_underlying(rhino_gumball_control_flags_relocate)
                                       | std::to_underlying(rhino_gumball_control_flags_menu)
                                       | std::to_underlying(rhino_gumball_control_flags_translate_xy)
                                       | std::to_underlying(rhino_gumball_control_flags_translate_yz)
                                       | std::to_underlying(rhino_gumball_control_flags_translate_zx);

constexpr std::array controls{
    values::Row{.encoded = rhino_gumball_control_flags_relocate, .decoded = &CRhinoGumballAppearance::m_bEnableRelocate},
    values::Row{.encoded = rhino_gumball_control_flags_menu, .decoded = &CRhinoGumballAppearance::m_bEnableMenu},
    values::Row{.encoded = rhino_gumball_control_flags_translate_x, .decoded = &CRhinoGumballAppearance::m_bEnableXTranslate},
    values::Row{.encoded = rhino_gumball_control_flags_translate_y, .decoded = &CRhinoGumballAppearance::m_bEnableYTranslate},
    values::Row{.encoded = rhino_gumball_control_flags_translate_z, .decoded = &CRhinoGumballAppearance::m_bEnableZTranslate},
    values::Row{.encoded = rhino_gumball_control_flags_translate_xy, .decoded = &CRhinoGumballAppearance::m_bEnableXYTranslate},
    values::Row{.encoded = rhino_gumball_control_flags_translate_yz, .decoded = &CRhinoGumballAppearance::m_bEnableYZTranslate},
    values::Row{.encoded = rhino_gumball_control_flags_translate_zx, .decoded = &CRhinoGumballAppearance::m_bEnableZXTranslate},
    values::Row{.encoded = rhino_gumball_control_flags_rotate_x, .decoded = &CRhinoGumballAppearance::m_bEnableXRotate},
    values::Row{.encoded = rhino_gumball_control_flags_rotate_y, .decoded = &CRhinoGumballAppearance::m_bEnableYRotate},
    values::Row{.encoded = rhino_gumball_control_flags_rotate_z, .decoded = &CRhinoGumballAppearance::m_bEnableZRotate},
    values::Row{.encoded = rhino_gumball_control_flags_scale_x, .decoded = &CRhinoGumballAppearance::m_bEnableXScale},
    values::Row{.encoded = rhino_gumball_control_flags_scale_y, .decoded = &CRhinoGumballAppearance::m_bEnableYScale},
    values::Row{.encoded = rhino_gumball_control_flags_scale_z, .decoded = &CRhinoGumballAppearance::m_bEnableZScale},
    values::Row{.encoded = rhino_gumball_control_flags_extrude_x, .decoded = &CRhinoGumballAppearance::m_bEnableXExtrude},
    values::Row{.encoded = rhino_gumball_control_flags_extrude_y, .decoded = &CRhinoGumballAppearance::m_bEnableYExtrude},
    values::Row{.encoded = rhino_gumball_control_flags_extrude_z, .decoded = &CRhinoGumballAppearance::m_bEnableZExtrude}
};

static_assert(controls.size() + 1U == magic_enum::enum_count<rhino_gumball_control_flags, magic_enum::as_flags<>>());

// --- [TYPES] ---------------------------------------------------------------------------

struct Handle {
    rhino_gumball_action action{rhino_gumball_action_rest};
    unsigned int directions{};
    int axis{-1};
    ON_3dVector along{ON_3dVector::ZeroVector};
    rhino_gumball_direction_kind kind{rhino_gumball_direction_kind_none};
    int slot{-1};
    bool shift{};
    bool command{};
    bool copy{};

    auto by_quantity(std::invocable auto distance, std::invocable auto angle, std::invocable auto factor) const {
        switch (action) {
        case rhino_gumball_action_scale:
            return factor();
        case rhino_gumball_action_rotate:
            return angle();
        case rhino_gumball_action_rest:
        case rhino_gumball_action_translate:
        case rhino_gumball_action_extrude:
        case rhino_gumball_action_cut:
        case rhino_gumball_action_extend:
        case rhino_gumball_action_loft:
            return distance();
        }
        __builtin_verbose_trap("gumball", "invalid action");
    }

    auto planar() const -> bool { return axis >= 0 && !std::has_single_bit(directions); }

    auto accepts_number() const -> bool { return action == rhino_gumball_action_scale || action == rhino_gumball_action_rotate || !along.IsZero(); }

    auto number(double value, ON::AngleUnitSystem units = ON::AngleUnitSystem::Degrees) const -> double {
        const bool turn = action == rhino_gumball_action_rotate;
        const double amount = turn ? value * ON::AngleUnitScale(units, ON::AngleUnitSystem::Radians) : value;
        NSEvent* const event = NSApp.currentEvent;
        const bool reverse = (turn || action == rhino_gumball_action_translate) && event.type == NSEventTypeKeyDown && (event.modifierFlags & NSEventModifierFlagShift) != 0U;
        return reverse ? -amount : amount;
    }
};

struct Pose {
    CRhinoGumballFrame frame;
    ON_Line line{ON_Line::UnsetLine};
    ON_Xform delta{ON_Xform::IdentityTransformation};
    double radians{};
    double unrounded{};
    ON_3dVector factors{1.0, 1.0, 1.0};
};

struct Accepted {
    Pose pose;
    rhino_gumball_drag result;
    std::optional<widgets::Pane> pane;
    std::optional<widgets::Pointer> pointer;
};

struct Press {
    ON_2dPoint screen;
    std::optional<double> constraint{};
    ON_3dPoint anchor;
    Handle handle;
    CRhinoGumballFrame baseline;
    CRhinoGumballPickResult pick;
    unsigned int viewport;
    ON_UUID id;
    bool snappy;
    bool travelled{};
    bool planar_scale{};
    bool option_down{};
    bool copy_requested{};
    std::optional<Accepted> accepted{};

    auto option(bool down) -> bool {
        const bool previous = std::exchange(option_down, down);
        const bool tapped = down && !previous;
        copy_requested = copy_requested != tapped;
        return copy_requested;
    }

    auto sample(std::uint32_t keys) -> Handle {
        auto next = handle;
        next.shift = (keys & NSEventModifierFlagShift) != 0U;
        next.command = (keys & NSEventModifierFlagCommand) != 0U;
        next.copy = option((keys & NSEventModifierFlagOption) != 0U);
        next.action = !planar_scale ? handle.action : next.shift && !next.command ? rhino_gumball_action_scale : rhino_gumball_action_translate;
        return next;
    }

    auto scaling(const Handle& active) const -> bool { return planar_scale && active.action == rhino_gumball_action_scale; }

    auto mode(const Handle& active) const -> GUMBALL_MODE { return scaling(active) ? static_cast<GUMBALL_MODE>(gb_mode_scalexy + active.axis) : pick.m_gumball_mode; }

    auto scale_mode(const CRhinoGumballDragSettings& settings) const -> int { return settings.m_bSnappingEnabled ? settings.m_scale_mode : baseline.m_scale_mode; }
};

struct Placement {
    ON::active_space space;
    double tolerance;
    bool restricted;
};

struct Hover {
    GUMBALL_MODE mode{gb_mode_nothing};
    unsigned int viewport{};
    int edge{-1};

    auto operator==(const Hover&) const -> bool = default;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SUBJECTS]

auto viewport_for(const CRhinoDoc& document, const rhino_uuid& id) -> std::expected<std::optional<const CRhinoViewport&>, values::Rhino_error> {
    const auto active = [&] { return borrowed(document.ActiveView()).transform([](const CRhinoView& view) static -> const CRhinoViewport& { return view.ActiveViewport(); }); };
    return ON_UuidIsNil(std::bit_cast<ON_UUID>(id)) ? std::expected<std::optional<const CRhinoViewport&>, values::Rhino_error>{active()}
                                                    : viewport::viewport_in(document, id).transform([](const CRhinoViewport& port) static { return borrowed(&port); });
}

auto subjects_of(std::uint32_t document, std::span<const rhino_object_reference> references) -> std::expected<std::vector<CRhinoObjRef>, values::Rhino_error> {
    return traverse(references, [document](const rhino_object_reference& subject) {
        const auto& target = subject.component;
        return require(target.object.document == document, values::Rhino_error::mismatched).and_then([&] {
            return build_from(
                [&](const CRhinoObject& object, ON_COMPONENT_INDEX component) {
                    const bool live = !object.IsDeleted() && (subject.runtime_serial == 0U || object.RuntimeSerialNumber() == subject.runtime_serial);
                    return require(live, values::Rhino_error::missing).and_then([&] {
                        const auto reference = values::reference_to(object, component);
                        const auto* const part = component.IsSet() ? reference.Geometry() : nullptr;
                        return require(component.m_type == ON_COMPONENT_INDEX::no_type || (part != nullptr && part != object.Geometry()), values::Rhino_error::unsupported).transform([&] {
                            return reference;
                        });
                    });
                },
                values::object_of(target.object),
                values::component_index_of(target.component));
        });
    });
}

auto space_in(const CRhinoViewport& viewport) -> ON::active_space { return viewport.IsPageViewMainViewport() ? ON::active_space::page_space : ON::active_space::model_space; }

auto placement_of(const CRhinoDoc& document, std::optional<const CRhinoViewport&> viewport, std::span<const CRhinoObjRef> subjects) -> std::expected<Placement, values::Rhino_error> {
    const auto* const first = subjects.empty() ? nullptr : subjects.front().Object();
    const auto space = viewport ? space_in(*viewport) : first != nullptr ? first->Attributes().m_space : document.ActiveSpace();
    const auto include = [&](bool restricted, const CRhinoObjRef& reference) {
        return present(reference.Object(), values::Rhino_error::missing).and_then([&](const CRhinoObject& object) {
            const auto& attributes = object.Attributes();
            const bool bound = !ON_UuidIsNil(attributes.m_viewport_id);
            return require(!object.IsDeleted() && attributes.m_space == space && (!bound || (viewport && attributes.m_viewport_id == viewport->ViewportId())), values::Rhino_error::mismatched)
                .transform([=] { return restricted || bound; });
        });
    };
    return data::outcomes::fold(subjects, space == ON::active_space::page_space, include).transform([&](bool restricted) {
        return Placement{.space = space, .tolerance = values::units_in(document, space).m_absolute_tolerance, .restricted = restricted};
    });
}

auto box_in(std::span<const CRhinoObjRef> subjects, const ON_Plane& plane) -> std::expected<ON_BoundingBox, values::Rhino_error> {
    ON_Xform to_plane;
    ON_BoundingBox bounds = ON_BoundingBox::EmptyBoundingBox;
    return require(to_plane.ChangeBasis(ON_Plane::World_xy, plane), values::Rhino_error::invalid)
        .and_then([&] {
            return each(subjects, [&](const CRhinoObjRef& subject) {
                const auto* const object = subject.Object();
                ON_BoundingBox box;
                return require(object != nullptr && !object->IsDeleted(), values::Rhino_error::missing).and_then([&] {
                    const auto component = [&] {
                        const auto* const geometry = subject.Geometry();
                        return geometry != nullptr && geometry->GetTightBoundingBox(box, false, &to_plane);
                    };
                    const bool measured = subject.GeometryComponentIndex().IsSet() ? component() : object->GetTightBoundingBox(box, false, &to_plane);
                    return require(measured && box.IsValid() && bounds.Union(box), values::Rhino_error::declined);
                });
            });
        })
        .transform([&] { return bounds; });
}

// --- [FRAMES]

constexpr auto bit(int axis) -> unsigned int { return 1U << static_cast<unsigned int>(axis); }

constexpr auto pair_of(int axis) -> unsigned int { return bit(axis) | bit((axis + 1) % axes); }

constexpr auto locked_axes(int mode) -> std::optional<unsigned int> {
    constexpr std::array locks{0U, pair_of(0), pair_of(1), pair_of(2), all_axes};
    return mode >= 0 && std::cmp_less(mode, locks.size()) ? std::optional{locks[static_cast<std::size_t>(mode)]} : std::nullopt;
}

auto encode(const CRhinoGumballFrame& frame) -> rhino_gumball_frame {
    return rhino_gumball_frame{
        .plane = values::plane_record(frame.m_plane),
        .scale_grip_distance = std::bit_cast<rhino_vector>(frame.m_scale_grip_distance),
        .scale_mode = frame.m_scale_mode,
        .extend_axes = frame.m_iExtendAxis >= 0 && frame.m_iExtendAxis < axes ? bit(frame.m_iExtendAxis) : 0U
    };
}

constexpr auto vector_of = [](const rhino_vector& vector) static noexcept { return std::bit_cast<ON_3dVector>(vector); };

constexpr auto states_one_axis(std::uint32_t mask) -> bool { return mask <= all_axes && std::popcount(mask) <= 1; }

constexpr auto axis_of(std::uint32_t mask) -> signed char { return static_cast<signed char>(mask == 0U ? -1 : std::countr_zero(mask)); }

auto frame_of(const rhino_gumball_frame& requested) -> std::expected<CRhinoGumballFrame, values::Rhino_error> {
    const auto distance = vector_of(requested.scale_grip_distance);
    return require(locked_axes(requested.scale_mode) && states_one_axis(requested.extend_axes) && distance.IsValid(), values::Rhino_error::invalid)
        .and_then([&] { return values::plane_of(requested.plane); })
        .and_then([&](const ON_Plane& plane) { return filled(CRhinoGumballFrame{}, values::Rhino_error::invalid, [&](CRhinoGumballFrame& frame) { return frame.SetFromPlane(plane); }); })
        .transform([&](CRhinoGumballFrame frame) {
            frame.m_scale_grip_distance = distance;
            frame.m_scale_mode = requested.scale_mode;
            frame.m_iExtendAxis = axis_of(requested.extend_axes);
            return frame;
        });
}

template <typename Kind>
auto kind_of(const CRhinoObjRef& subject) -> std::optional<const Kind&> {
    const auto* const geometry = subject.Geometry();
    const ON_Object* const source = std::derived_from<Kind, CRhinoObject> ? (subject.GeometryComponentIndex().IsSet() ? nullptr : static_cast<const ON_Object*>(subject.Object()))
                                    : std::same_as<Kind, ON_PlaneSurface> ? ON_ClippingPlaneSurface::Cast(geometry)
                                                                          : geometry;
    return borrowed(Kind::Cast(source));
}

auto from_subject(CRhinoGumballFrame& frame, const CRhinoObjRef& subject, double tolerance, const std::optional<ON_Plane>& basis = {}) -> bool {
    const auto apply = [&]<typename Kind, typename... Tolerance>(bool (CRhinoGumballFrame::*place)(const Kind&, Tolerance...), auto size) {
        const auto source = kind_of<Kind>(subject);
        return source && (basis ? (frame.*size)(*basis, *source, static_cast<Tolerance>(tolerance)...) : (frame.*place)(*source, static_cast<Tolerance>(tolerance)...));
    };
    const auto annotation = basis ? kind_of<CRhinoAnnotation>(subject) : std::nullopt;
    return (annotation && frame.SetScaleFromAnnotation(*basis, *annotation)) || std::apply([&](auto... methods) { return (... || apply(methods.first, methods.second)); }, geometry_frames);
}

auto set_distances(CRhinoGumballFrame& frame, std::uint32_t mask, const ON_3dVector& distances) -> void {
    auto chosen = std::views::indices(axes) | std::views::filter([mask](int axis) { return (mask & bit(axis)) != 0U; });
    std::ranges::for_each(chosen, [&](int axis) { frame.m_scale_grip_distance[axis] = distances[axis]; });
}

auto size_frame(CRhinoGumballFrame& frame, std::span<const CRhinoObjRef> subjects, double tolerance, const ON_BoundingBox& bounds, std::uint32_t derive) -> std::expected<void, values::Rhino_error> {
    const auto authored = frame.m_scale_grip_distance;
    const bool sized = derive == 0U || subjects.empty() || (subjects.size() == 1U && from_subject(frame, subjects.front(), tolerance, frame.m_plane))
                       || frame.SetScaleFromBoundingBox(ON_Plane{frame.m_plane}, bounds);
    return require(sized, values::Rhino_error::declined).transform([&] { set_distances(frame, ~derive, authored); });
}

auto measure_scale(CRhinoGumballFrame& frame, double tolerance, std::span<const CRhinoObjRef> subjects, std::uint32_t derive) -> std::expected<void, values::Rhino_error> {
    return derive == 0U || subjects.empty() ? all<values::Rhino_error>()
                                            : box_in(subjects, frame.m_plane).and_then([&](const ON_BoundingBox& bounds) { return size_frame(frame, subjects, tolerance, bounds, derive); });
}

auto subject_basis(const CRhinoObjRef& subject) -> ON_Plane {
    return borrowed(subject.Object())
        .transform([&](const CRhinoObject& object) {
            const auto component = subject.GeometryComponentIndex();
            return object.IsDeleted() ? ON_Plane::UnsetPlane : object.ObjectFrame(component.IsSet() ? component : ON_COMPONENT_INDEX::WholeObject, CRhinoObject::objectframe_standard);
        })
        .value_or(ON_Plane::UnsetPlane);
}

auto plane_in(rhino_gumball_basis basis, std::optional<const CRhinoViewport&> viewport, std::optional<const CRhinoObjRef&> reference) -> std::expected<ON_Plane, values::Rhino_error> {
    switch (basis) {
    case rhino_gumball_basis_object:
    case rhino_gumball_basis_geometry:
        return !reference ? std::expected<ON_Plane, values::Rhino_error>{ON_Plane::World_xy} : values::check(subject_basis(*reference));
    case rhino_gumball_basis_world:
        return ON_Plane::World_xy;
    case rhino_gumball_basis_construction:
        return present(viewport, values::Rhino_error::missing).and_then([](const CRhinoViewport& view) static { return values::check(view.ConstructionPlane().m_plane); });
    case rhino_gumball_basis_view:
        return present(viewport, values::Rhino_error::missing).and_then([](const CRhinoViewport& view) static {
            return filled(ON_Plane{}, values::Rhino_error::declined, [&](ON_Plane& plane) { return view.VP().GetCameraFrame(plane); });
        });
    }
    return std::unexpected{values::Rhino_error::invalid};
}

auto frame_for(
    const rhino_gumball_placement& placement, std::optional<const CRhinoViewport&> viewport, std::span<const CRhinoObjRef> subjects, std::optional<const CRhinoObjRef&> reference, double tolerance)
    -> std::expected<rhino_gumball_placed_frame, values::Rhino_error> {
    CRhinoGumballFrame frame;
    const bool from_geometry = placement.plane == nullptr && placement.basis == rhino_gumball_basis_geometry && reference && from_subject(frame, *reference, tolerance);
    const auto basis = placement.plane != nullptr ? values::plane_of(*placement.plane) : from_geometry ? values::check(frame.m_plane) : plane_in(placement.basis, viewport, reference);
    const auto fixed = decode_optional(borrowed(placement.pivot), values::point_of);
    return build_from(
        [&](const ON_Plane& plane, const std::optional<ON_3dPoint>& pivot) {
            return box_in(subjects, plane).and_then([&](ON_BoundingBox bounds) {
                const bool own_origin = subjects.size() == 1U && reference && &*reference == &subjects.front() && placement.basis < rhino_gumball_basis_world;
                const bool center = !subjects.empty() && (placement.center_on_bounds || (placement.plane == nullptr && !own_origin));
                const auto middle = center ? bounds.Center() : ON_3dPoint::Origin;
                const auto origin = pivot ? *pivot : center ? plane.PointAt(middle.x, middle.y, middle.z) : plane.origin;
                const auto moved = origin - plane.origin;
                const ON_3dVector offset{moved * plane.xaxis, moved * plane.yaxis, moved * plane.zaxis};
                const auto local = bounds.IsValid() ? ON_BoundingBox{bounds.m_min - offset, bounds.m_max - offset} : bounds;
                const auto derived = from_geometry && own_origin && !pivot && !center ? 0U : all_axes & ~placement.scale_axes;
                return require((from_geometry || frame.SetFromPlane(plane)) && frame.SetCenter(origin), values::Rhino_error::declined)
                    .and_then([&] { return size_frame(frame, subjects, tolerance, local, derived); })
                    .transform([&] {
                        set_distances(frame, placement.scale_axes, vector_of(placement.scale_distance));
                        std::ranges::for_each(borrowed(placement.scale_mode), [&](rhino_gumball_scale_mode mode) { frame.m_scale_mode = mode; });
                        return rhino_gumball_placed_frame{.frame = encode(frame), .local_bounds = std::bit_cast<rhino_bounding_box>(local)};
                    });
            });
        },
        basis,
        fixed);
}

auto realigned(CRhinoGumballFrame frame, std::span<const CRhinoObjRef> subjects, const CRhinoViewport& viewport, std::optional<ON_Plane> basis, std::uint32_t scale_axes)
    -> std::expected<CRhinoGumballFrame, values::Rhino_error> {
    auto plane = basis ? *basis : subjects.size() == 1U ? subject_basis(subjects.front()) : ON_Plane::World_xy;
    plane.SetOrigin(frame.Center());
    ON_Xform rotation;
    rotation.Rotation(frame.m_plane, plane);
    const auto distances = frame.m_scale_grip_distance;
    return require(plane.IsValid() && frame.Transform(rotation), values::Rhino_error::declined)
        .and_then([&] {
            frame.m_scale_grip_distance = distances;
            return values::open_document(viewport.DocumentRuntimeSerialNumber()).and_then([&](const CRhinoDoc& document) {
                return placement_of(document, viewport, subjects).and_then([&](Placement placement) { return measure_scale(frame, placement.tolerance, subjects, scale_axes); });
            });
        })
        .transform([&] { return std::move(frame); });
}

}

extern "C" rhino_status rhino_gumball_frames_read(const rhino_gumball_placement* placement, rhino_rows frames) noexcept {
    return values::boundary(
        frames,
        [](const rhino_gumball_placement& requested) static {
            const auto laid_out = [&](const CRhinoDoc& document, std::optional<const CRhinoViewport&> viewport, std::span<const CRhinoObjRef> subjects) {
                return placement_of(document, viewport, subjects).and_then([&](Placement location) {
                    const auto reference = requested.reference_index != nullptr ? std::optional<const CRhinoObjRef&>{subjects[*requested.reference_index]} : std::nullopt;
                    const auto resolve = [&](std::span<const CRhinoObjRef> group) {
                        return frame_for(requested, viewport, group, reference ? reference : group.size() == 1U ? std::optional<const CRhinoObjRef&>{group.front()} : std::nullopt, location.tolerance);
                    };
                    return requested.individual ? traverse(subjects, [&](const CRhinoObjRef& subject) { return resolve(std::span{&subject, 1U}); })
                                                : resolve(subjects).transform([](const rhino_gumball_placed_frame& row) static { return std::vector{row}; });
                });
            };
            return values::document_of(requested.document).and_then([&](const CRhinoDoc& document) {
                return require(requested.scale_axes <= all_axes && vector_of(requested.scale_distance).IsValid() && (requested.scale_mode == nullptr || locked_axes(*requested.scale_mode))
                                   && (requested.reference_index == nullptr || *requested.reference_index < requested.subject_count),
                    values::Rhino_error::invalid)
                    .and_then([&] { return require(requested.subject_count != 0U || requested.individual || requested.plane != nullptr, values::Rhino_error::missing); })
                    .and_then([&] { return values::enumerator_of(requested.basis); })
                    .and_then([&](rhino_gumball_basis) {
                        return build_from(std::bind_front(laid_out, std::cref(document)),
                            viewport_for(document, requested.viewport),
                            values::elements_of(requested.subjects, requested.subject_count).and_then(std::bind_front(subjects_of, requested.document)));
                    });
            });
        },
        borrowed(placement));
}

extern "C" rhino_status rhino_gumball_frame_xform_read(const rhino_gumball_frame* from, const rhino_gumball_frame* to, rhino_gumball_scale_mode mode, rhino_xform* xform) noexcept {
    return values::boundary(
        borrowed(xform),
        [mode](const rhino_gumball_frame& first, const rhino_gumball_frame& last) {
            return require(locked_axes(mode).has_value(), values::Rhino_error::invalid).and_then([&] {
                return build_from(
                    [mode](const CRhinoGumballFrame& base, const CRhinoGumballFrame& accepted) {
                        return filled(ON_Xform{}, values::Rhino_error::declined, [&](ON_Xform& moved) {
                            return CRhinoGumballFrame::GetXform(base, accepted, mode, moved) && moved.IsValid();
                        }).transform([](const ON_Xform& moved) static { return std::bit_cast<rhino_xform>(moved); });
                    },
                    frame_of(first),
                    frame_of(last));
            });
        },
        borrowed(from),
        borrowed(to));
}

// --- [HANDLES]

namespace {

auto handle_of(const CRhinoGumballFrame& frame, const CRhinoGumballPickResult& pick) -> std::optional<Handle> {
    static constexpr std::array groups{
        values::Row{.encoded = gb_mode_translatex, .decoded = rhino_gumball_action_translate},
        values::Row{.encoded = gb_mode_translatexy, .decoded = rhino_gumball_action_translate},
        values::Row{.encoded = gb_mode_scalex, .decoded = rhino_gumball_action_scale},
        values::Row{.encoded = gb_mode_scalexy, .decoded = rhino_gumball_action_scale},
        values::Row{.encoded = gb_mode_rotatex, .decoded = rhino_gumball_action_rotate},
        values::Row{.encoded = gb_mode_extrudex, .decoded = rhino_gumball_action_extrude},
        values::Row{.encoded = gb_mode_cutx, .decoded = rhino_gumball_action_cut}
    };
    const auto mode = pick.m_gumball_mode;
    const auto grouped = [&] {
        return data::outcomes::find(groups, [mode](const auto& row) { return mode >= row.encoded && mode - row.encoded < axes; }).transform([&](const auto& row) {
            const int axis = mode - row.encoded;
            const bool planar = row.encoded == gb_mode_translatexy || row.encoded == gb_mode_scalexy;
            return Handle{.action = row.decoded, .directions = planar ? pair_of(axis) : bit(axis), .axis = axis, .along = planar ? ON_3dVector::ZeroVector : frame.Axis(axis)};
        });
    };
    const auto uvn = [&] {
        const bool edge = mode == gb_mode_uvn_extraordinary;
        const int slot = edge ? pick.m_uvn_extraordinary_index : mode - gb_mode_uvn_east;
        ON_Line line = ON_Line::UnsetLine;
        ON_3dVector direction = ON_3dVector::ZeroVector;
        const bool found = edge ? slot >= 0 && frame.TryGetUvnExtraordinaryDirection(slot, direction) : frame.TryGetUvnLine(mode, line);
        auto along = edge ? direction : line.Direction();
        return found && along.Unitize()
                   ? std::optional{Handle{
                         .action = rhino_gumball_action_translate, .along = along, .kind = edge ? rhino_gumball_direction_kind_edge : rhino_gumball_direction_kind_compass, .slot = slot
                     }}
                   : std::nullopt;
    };
    return mode == gb_mode_translatefree ? std::optional{Handle{.action = rhino_gumball_action_translate, .directions = all_axes}} : pick.IsUvnPick() ? uvn() : grouped();
}

auto capture(const CRhinoGumball& base, const CRhinoGumballPickResult& pick, const CRhinoViewport& viewport, const widgets::Pointer& pointer, bool snappy, bool stepped) -> std::optional<Press> {
    CRhinoGumballFrame frame = base.m_frame;
    frame.SetActiveUvnExtraordinaryDirection(pick.m_uvn_extraordinary_index);
    const auto handle = stepped && pick.m_gumball_mode == gb_mode_menu ? std::optional{Handle{}} : handle_of(frame, pick);
    return handle.transform([&](const Handle& selected) {
        const auto& appearance = base.m_appearance;
        const auto scaling = (appearance.m_bEnableXScale ? bit(0) : 0U) | (appearance.m_bEnableYScale ? bit(1) : 0U) | (appearance.m_bEnableZScale ? bit(2) : 0U);
        Press held{
            .screen = pointer.screen,
            .anchor = pick.PickPoint(snappy),
            .handle = selected,
            .baseline = std::move(frame),
            .pick = pick,
            .viewport = viewport.RuntimeSerialNumber(),
            .id = viewport.ViewportId(),
            .snappy = snappy,
            .planar_scale = stepped && selected.action == rhino_gumball_action_translate && selected.planar() && (scaling & selected.directions) == selected.directions
        };
        held.handle = held.sample(pointer.modifiers);
        return held;
    });
}

auto intent(const Handle& handle, int extend_axis, bool geometry_actions) -> rhino_gumball_action {
    const bool extend = extend_axis >= 0 && extend_axis < axes;
    const bool modifier = geometry_actions && handle.command;
    switch (handle.action) {
    case rhino_gumball_action_rotate:
        return !modifier ? handle.action : handle.shift && extend && extend_axis != handle.axis ? rhino_gumball_action_extend : rhino_gumball_action_loft;
    case rhino_gumball_action_extrude:
        return handle.shift && extend_axis == handle.axis ? rhino_gumball_action_extend : handle.action;
    case rhino_gumball_action_translate:
    case rhino_gumball_action_scale:
        return modifier && handle.directions != all_axes ? rhino_gumball_action_extrude : handle.action;
    case rhino_gumball_action_rest:
    case rhino_gumball_action_cut:
    case rhino_gumball_action_extend:
    case rhino_gumball_action_loft:
        return handle.action;
    }
    __builtin_verbose_trap("gumball", "invalid action");
}

auto copy_flag(rhino_gumball_action action) -> rhino_gumball_edit_flags {
    constexpr std::array transforms{rhino_gumball_action_translate, rhino_gumball_action_rotate, rhino_gumball_action_scale};
    return action == rhino_gumball_action_rest ? rhino_gumball_edit_flags_none : std::ranges::contains(transforms, action) ? rhino_gumball_edit_flags_copy : rhino_gumball_edit_flags_separate;
}

auto edits_of(const Handle& handle, rhino_gumball_action action, std::span<const CRhinoObjRef> subjects) -> rhino_gumball_edit_flags {
    const bool extrusion = action == rhino_gumball_action_extrude && handle.action == rhino_gumball_action_extrude;
    const bool cut = action == rhino_gumball_action_cut;
    const bool split = cut && !subjects.empty() && std::ranges::all_of(subjects, [](const CRhinoObjRef& subject) {
        const ON_Curve* const curve = subject.Curve();
        return curve != nullptr && !curve->IsClosed();
    });
    return values::held_flags(std::array{
        values::Row{.encoded = copy_flag(action), .decoded = handle.copy},
        values::Row{.encoded = rhino_gumball_edit_flags_open, .decoded = extrusion && handle.command},
        values::Row{.encoded = rhino_gumball_edit_flags_both_sides, .decoded = (extrusion || cut) && handle.shift},
        values::Row{.encoded = rhino_gumball_edit_flags_boss, .decoded = cut && handle.command && !split},
        values::Row{.encoded = rhino_gumball_edit_flags_split, .decoded = split}
    });
}

// --- [SOLVING]

auto coordinates(auto along) -> ON_3dVector { return ON_3dVector{along(0), along(1), along(2)}; }

auto factors_of(const CRhinoGumballFrame& base, const ON_Xform& delta) -> ON_3dVector {
    return coordinates([&](int axis) { return (delta * base.Axis(axis)) * base.Axis(axis); });
}

auto scale_axes(const Press& press, int mode) -> unsigned int {
    const unsigned int picked = press.handle.directions;
    const unsigned int locked = locked_axes(mode).value_or(0U);
    return (picked & locked) != 0U ? picked | locked : picked;
}

auto scaled(const Press& press, int mode, double factor) -> Pose {
    const auto affected = scale_axes(press, mode);
    const auto factors = coordinates([&](int axis) { return (affected & bit(axis)) != 0U ? factor : 1.0; });
    Pose pose{.frame = press.baseline, .factors = factors};
    pose.frame.m_scale_grip_distance = coordinates([&](int axis) {
        const double authored = press.baseline.m_scale_grip_distance[axis];
        return press.baseline.ScaleGripDistance(axis) == 0.0 ? authored : authored * factors[axis];
    });
    pose.delta = ON_Xform::ScaleTransformation(press.baseline.m_plane, factors.x, factors.y, factors.z);
    return pose;
}

auto shifted(const Press& press, const ON_3dVector& distance) -> Pose {
    Pose pose{.frame = press.baseline, .line = ON_Line{press.anchor, press.anchor + distance}};
    pose.delta = distance.IsZero() || pose.frame.Translate(distance) ? ON_Xform::TranslationTransformation(distance) : ON_Xform::Nan;
    return pose;
}

auto rotated(const Press& press, double radians, ON_Line line = ON_Line::UnsetLine) -> Pose {
    const auto& origin = press.baseline.Center();
    const ON_Xform delta = ON_Xform::RotationTransformationFromAngleRadians(radians, press.handle.along, origin);
    Pose pose{.frame = press.baseline, .line = line.IsValid() ? line : ON_Line{origin, delta * press.anchor}, .delta = delta, .radians = radians, .unrounded = radians};
    pose.delta = delta.IsIdentity() || pose.frame.Transform(delta) ? delta : ON_Xform::Nan;
    return pose;
}

auto exact(const Press& press, const Handle& handle, int mode, double number) -> Pose {
    return handle.by_quantity([&] { return shifted(press, number * handle.along); }, [&] { return rotated(press, number); }, [&] { return scaled(press, mode, number); });
}

auto scale_extent(const Press& press, double start) -> double { return press.handle.planar() ? press.anchor.DistanceTo(press.baseline.Center()) : std::abs(start); }

auto projected(const Press& press, const Handle& handle, const widgets::Pointer& pointer, const CRhinoGumballDragSettings& settings, const rhino_gumball_steps& steps, std::optional<double> constraint)
    -> std::expected<Pose, values::Rhino_error> {
    const auto pick = press.mode(handle);
    CRhinoGumballFrame solver = press.baseline;
    const int scale_mode = press.scale_mode(settings);
    const bool scale = handle.action == rhino_gumball_action_scale;
    const auto required = scale ? scale_axes(press, scale_mode) : 0U;
    const ON_3dVector radial = press.anchor - press.baseline.Center();
    solver.m_scale_grip_distance = coordinates([&](int axis) {
        const bool missing = (required & bit(axis)) != 0U && solver.ScaleGripDistance(axis) == 0.0;
        return missing ? radial * solver.Axis(axis) : solver.m_scale_grip_distance[axis];
    });
    const bool geometry = steps.prefer_geometry && pointer.snap && pointer.snap->source == rhino_display_snap_source_geometry;
    ON_3dPoint point;
    Pose raw{.frame = solver};
    const bool solved = solver.GetDragToPoint(pick, pointer.point, pointer.ray, point) && solver.DragTo(pick, settings, press.anchor, point, raw.frame, raw.line);
    return require(solved, values::Rhino_error::declined).and_then([&] {
        const auto scale_pose = [&] {
            const auto first = data::outcomes::find(std::views::indices(axes), [&](int axis) { return (handle.directions & bit(axis)) != 0U && solver.ScaleGripDistance(axis) != 0.0; });
            return present(first, values::Rhino_error::declined).transform([&](int axis) {
                const double start = solver.ScaleGripDistance(axis);
                const double factor = raw.frame.m_scale_grip_distance[axis] / start;
                const double extent = scale_extent(press, start);
                const double ratio = constraint ? std::copysign(*constraint / extent, factor) : geometry || steps.scale <= 0.0 ? factor : 1.0 + widgets::stepped(factor - 1.0, steps.scale);
                Pose pose = scaled(press, scale_mode, ratio);
                pose.line = ON_Line{press.anchor, pose.delta * press.anchor};
                return pose;
            });
        };
        const auto rotate_pose = [&] {
            const double angle = CRhinoGumballFrame::StatusValue(solver, raw.frame, scale_mode, pick);
            return values::valid(angle).transform([&](double radians) {
                const double previous_turn = press.accepted ? press.accepted->pose.unrounded : 0.0;
                const double continuous = previous_turn + std::remainder(radians - previous_turn, ON_2PI);
                const double value = widgets::stepped(continuous, constraint.value_or(geometry ? 0.0 : steps.turn));
                auto pose = rotated(press, value, !std::islessgreater(value, continuous) ? raw.line : ON_Line::UnsetLine);
                pose.unrounded = continuous;
                return pose;
            });
        };
        const auto translate_pose = [&] {
            const ON_3dVector distance = raw.frame.Center() - solver.Center();
            const auto along = [&](const ON_3dVector& axis) { return widgets::stepped(distance * axis, steps.move) * axis; };
            auto basis = std::views::indices(axes)
                         | std::views::filter([&](int axis) { return (handle.directions & bit(axis)) != 0U; })
                         | std::views::transform([&](int axis) { return along(solver.Axis(axis)); });
            const ON_3dVector snapped = constraint                      ? distance.UnitVector() * *constraint
                                        : geometry || steps.move <= 0.0 ? distance
                                        : !handle.along.IsZero()        ? along(handle.along)
                                                                        : std::ranges::fold_left(basis, ON_3dVector::ZeroVector, std::plus{});
            Pose pose = shifted(press, snapped);
            pose.line = raw.line.IsValid() ? ON_Line{raw.line.from, raw.line.to + (snapped - distance)} : raw.line;
            return std::expected<Pose, values::Rhino_error>{std::move(pose)};
        };
        return handle.by_quantity(translate_pose, rotate_pose, scale_pose);
    });
}

auto readout(const Handle& handle, const ON_3dVector& displacement, const ON_3dVector& factors, double radians) -> std::optional<widgets::Pane> {
    const auto measured = [](double value, bool distance) static { return ON_IsValid(value) ? std::optional{widgets::Pane{.value = value, .distance = distance, .drawn = false}} : std::nullopt; };
    return handle.by_quantity([&] { return measured(handle.along.IsZero() ? displacement.Length() : displacement * handle.along, true); },
        [=] { return measured(ON_DegreesFromRadians(radians), false); },
        [&] { return measured(factors[handle.axis], false); });
}

auto parsed(const ON_wString& text, const Press& press, const ON_UnitSystem& units) -> std::expected<double, values::Rhino_error> {
    const auto complete = [&](auto parse) {
        double value = ON_UNSET_VALUE;
        const int count = parse(text.Array(), &value);
        return values::valid(count > 0 && count == text.Length() ? value : ON_UNSET_VALUE);
    };
    const auto length = [&](bool scaling) {
        ON_ParseSettings settings = ON_ParseSettings::DefaultSettings;
        settings.SetContextAngleUnitSystem(RhinoParseDefaultAngleUnitSystem());
        ON::LengthUnitSystem input_units = ON::LengthUnitSystem::None;
        const auto distance = complete([&](const wchar_t* source, double* value) { return ON_ParseLengthExpression(source, text.Length(), settings, units, value, nullptr, &input_units); });
        return !scaling ? distance : distance.and_then([&](double value) {
            const double extent = scale_extent(press, press.baseline.ScaleGripDistance(press.handle.axis));
            ON__UINT32 first{};
            const bool relative = ON_DecodeWideChar(text.Array(), text.Length(), nullptr, &first) > 0 && (settings.IsUnaryMinus(first) || settings.IsUnaryPlus(first));
            return require(input_units != ON::LengthUnitSystem::None && extent > 0.0, values::Rhino_error::invalid).and_then([&] {
                return values::valid(relative ? 1.0 + value / extent : value / extent);
            });
        });
    };
    return press.handle.by_quantity(
        [&] { return length(false); }, [&] { return complete(RhinoParseAngle); }, [&] { return complete(RhinoParseNumber).or_else([&](values::Rhino_error) { return length(true); }); });
}

auto result_of(const CRhinoGumballFrame& base,
    const Pose& pose,
    const ON_Xform& prior,
    std::optional<const Press&> press,
    bool relocating,
    rhino_gumball_action action = rhino_gumball_action_rest,
    rhino_gumball_edit_flags edits = rhino_gumball_edit_flags_none) -> rhino_gumball_drag {
    const Handle selected = press ? press->handle : Handle{};
    const auto encoded = [](const ON_Xform& xform) { return std::bit_cast<rhino_xform>(xform); };
    const ON_Xform delta = relocating ? ON_Xform::IdentityTransformation : pose.delta;
    return {
        .frame = encode(pose.frame),
        .baseline = encode(base),
        .xform = encoded(delta * prior),
        .prior = encoded(prior),
        .delta = encoded(delta),
        .viewport = press.transform([](const Press& captured) { return std::bit_cast<rhino_uuid>(captured.id); }).value_or(rhino_uuid{}),
        .displacement = std::bit_cast<rhino_vector>(pose.frame.Center() - base.Center()),
        .factors = std::bit_cast<rhino_vector>(pose.factors),
        .along = std::bit_cast<rhino_vector>(selected.along),
        .radians = pose.radians,
        .mode = press ? press->pick.m_gumball_mode : gb_mode_nothing,
        .action = action,
        .edits = edits,
        .direction_kind = selected.kind,
        .direction_slot = selected.slot,
        .relocating = relocating,
        .reserved = {}
    };
}

// --- [PICKING]

auto sees(const CRhinoGumball& gumball, const CRhinoViewport& viewport) -> bool {
    const auto space = gumball.ActiveSpace();
    return space == ON::active_space::no_space || space == CRhinoViewport::ActiveSpaceFromViewType(viewport.View().m_view_type);
}

auto picked(const CRhinoGumball& gumball, const CRhinoViewport& viewport, const widgets::Pointer& pointer) -> std::optional<CRhinoGumballPickResult> {
    return widgets::context_at(viewport, pointer.screen, pointer.ray).and_then([&](CRhinoPickContext context) {
        const ON_BoundingBox box = gumball.BoundingBox(viewport);
        ON_Viewport fit = viewport.VP();
        double near_depth = fit.FrustumNear();
        double far_depth = fit.FrustumFar();
        ON_Xform from_clip;
        ON_Xform to_clip;
        const bool fitted = fit.GetBoundingBoxDepth(box, &near_depth, &far_depth, true)
                            && fit.SetFrustumNearFar(near_depth, far_depth, fit.PerspectiveMinNearDist(), fit.PerspectiveMinNearOverFar(), fit.TargetDistance(true))
                            && viewport.VP().GetXform(ON::clip_cs, ON::world_cs, from_clip) && fit.GetXform(ON::world_cs, ON::clip_cs, to_clip);
        const auto aperture = context.m_pick_region.ObjectToClipTransformation();
        context.m_pick_region.SetObjectToClipTransformation(fitted ? aperture * from_clip * to_clip : aperture);
        viewport::set_clipping(context, viewport);
        CRhinoGumballPickResult hit;
        return gumball.Pick(context, hit) && hit.m_gumball_mode != gb_mode_nothing ? std::optional{hit} : std::nullopt;
    });
}

auto constraint_of(const CRhinoGumballPickResult& pick, bool snappy) -> widgets::Constraint {
    const int kind = pick.m_drag_constraint;
    return kind == 1 || kind == 2 ? widgets::Constraint{pick.m_line_constraint}
           : kind == 3            ? widgets::Constraint{pick.CircleConstraint(snappy)}
           : kind == 4            ? widgets::Constraint{pick.m_plane_constraint}
                                  : widgets::Constraint{};
}

// --- [DRAGGERS]

struct Drag {
    CRhinoGumball base;
    std::span<const CRhinoObjRef> subjects;
    std::optional<rhino_gumball_steps> steps;
    std::optional<ON_Xform> pre_transform;
    ON_wString prompt;
    rhino_gumball_preview preview;
    unsigned int scope;
    std::uint32_t scale_axes;
    bool geometry_actions;
    std::optional<Press> press{};
    std::expected<void, values::Rhino_error> status{};
    bool busy{};

    auto eligible(const CRhinoViewport& viewport) const -> bool { return (scope == 0U || scope == viewport.RuntimeSerialNumber()) && sees(base, viewport); }

    auto deliver(auto callback, auto& value) -> std::expected<void, values::Rhino_error> {
        const boost::scope::scope_exit resumed{[this, prior = std::exchange(busy, true)] noexcept { busy = prior; }};
        const auto sent =
            status.and_then([&] { return values::outcome_of(callback == nullptr ? rhino_status_done : values::pooled_catch(std::identity{}, [&] { return callback(preview.context, &value); })); });
        return all(status, sent);
    }

    static auto recover(values::Rhino_error error) -> std::expected<void, values::Rhino_error> { return require(error == values::Rhino_error::declined, error); }

    auto draw(CRhinoDisplayPipeline& pipeline) -> void {
        const auto callback = std::exchange(preview.draw, nullptr);
        const boost::scope::scope_exit restore{[this, callback] noexcept { preview.draw = callback; }};
        status = deliver(callback, pipeline).or_else(recover);
    }

    auto update(const rhino_gumball_drag& result) -> std::expected<void, values::Rhino_error> {
        const auto delivered = deliver(preview.update, result);
        status = delivered.or_else(recover);
        return delivered;
    }

    auto accept(Pose pose, const ON_Xform& prior, bool relocating, const Handle& handle, std::optional<widgets::Pointer> pointer = {}) -> std::expected<rhino_gumball_drag, values::Rhino_error> {
        const auto action = relocating ? rhino_gumball_action_rest : intent(handle, press->baseline.m_iExtendAxis, geometry_actions);
        const auto result = result_of(press->baseline, pose, prior, *press, relocating, action, edits_of(handle, action, subjects));
        const auto pane = readout(handle, std::bit_cast<ON_3dVector>(result.displacement), pose.factors, pose.radians);
        return update(result).transform([&] {
            press->accepted.emplace(std::move(pose), result, pane, std::move(pointer));
            press->handle = handle;
            return result;
        });
    }

    auto option(bool down) -> void {
        const auto toggled = press.and_then([&](Press& held) {
            const bool before = held.copy_requested;
            const bool requested = held.option(down);
            return borrowed(!busy && requested != before && requested != held.handle.copy ? &held : nullptr);
        });
        const auto revise = [&](Accepted& accepted) {
            auto result = accepted.result;
            result.edits = static_cast<rhino_gumball_edit_flags>(result.edits ^ copy_flag(result.action));
            return update(result).transform([&] { accepted.result = result; });
        };
        std::ranges::for_each(toggled, [&](Press& held) {
            const bool committed = !held.accepted || revise(*held.accepted);
            held.handle.copy = held.handle.copy != committed;
            const auto shown = steps && held.accepted ? viewport::viewport_of(held.viewport) : std::nullopt;
            std::ranges::for_each(shown.and_then([](const CRhinoViewport& port) { return borrowed(port.ParentView()); }), [](CRhinoView& view) { view.Redraw(); });
        });
    }

    auto run(std::uint32_t serial, rhino_rows command_text) -> std::expected<rhino_gumball_drag, values::Rhino_error>;
};

class Dragger final : public CRhinoDisplayConduit, public widgets::Subject {
public:
    explicit Dragger(Drag& drag)
        : CRhinoDisplayConduit{CSupportChannels::SC_CALCBOUNDINGBOX | CSupportChannels::SC_DRAWOVERLAY},
          drag_{drag},
          gumball_{drag.base},
          prior_{drag.pre_transform.value_or(ON_Xform::IdentityTransformation)} {}

    auto ExecConduit(CRhinoDisplayPipeline& pipeline, UINT channel, bool&) -> bool override {
        return values::contain(true, [&] {
            auto available = borrowed(pipeline.GetRhinoVP()) | std::views::filter([this](const CRhinoViewport& port) { return drag_.eligible(port); });
            std::ranges::for_each(available, [&](const CRhinoViewport& port) {
                const auto serial = port.RuntimeSerialNumber();
                const bool active = drag_.press && drag_.press->viewport == serial;
                const auto settled = active ? std::optional<const Accepted&>{drag_.press->accepted} : std::nullopt;
                CRhinoGumball shown = gumball_;
                shown.m_frame.SetActiveUvnExtraordinaryDirection(active ? drag_.press->pick.m_uvn_extraordinary_index : hover_.viewport == serial ? hover_.edge : -1);
                const auto bounds = [&] {
                    m_pChannelAttrs->m_BoundingBox.Union(shown.BoundingBox(port));
                    std::ranges::for_each(settled, [&](const Accepted& held) {
                        shown.m_frame = held.pose.frame;
                        m_pChannelAttrs->m_BoundingBox.Union(shown.BoundingBox(port));
                    });
                };
                const auto overlay = [&] {
                    const auto highlight = active ? drag_.press->pick.m_gumball_mode : hover_.viewport == serial ? hover_.mode : gb_mode_nothing;
                    const auto motion = [&] {
                        shown.m_frame = settled->pose.frame;
                        shown.DrawDynamicGumball(pipeline, drag_.press->mode(drag_.press->handle), settled->pose.line, drag_.press->baseline);
                    };
                    settled ? motion() : shown.DrawStaticGumball(pipeline, highlight);
                };
                channel == CSupportChannels::SC_CALCBOUNDINGBOX ? bounds() : overlay();
            });
            return true;
        });
    }

    auto on_draw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint&, widgets::Clock::time_point) -> void override {
        auto pressed = borrowed(pipeline.GetRhinoVP()) | std::views::filter([this](const CRhinoViewport& port) {
            return drag_.press && drag_.press->handle.action != rhino_gumball_action_rest && port.RuntimeSerialNumber() == drag_.press->viewport;
        });
        std::ranges::for_each(pressed, [&](const CRhinoViewport&) { drag_.draw(pipeline); });
    }

    auto prompt() const -> ON_wString override { return drag_.prompt; }

    auto pane() const -> std::optional<widgets::Pane> override { return drag_.press && drag_.press->accepted ? drag_.press->accepted->pane : std::nullopt; }

    auto on_press(widgets::Defined_drag& getter, CRhinoViewport& viewport, const widgets::Pointer& pointer) -> void override {
        const auto start = [&] {
            const auto hit = drag_.eligible(viewport) ? picked(gumball_, viewport, pointer) : std::nullopt;
            const bool snappy = drag_.steps->style == rhino_gumball_drag_style_host ? CRhinoGumballAppearance::default_bSnappy : drag_.steps->style == rhino_gumball_drag_style_snappy;
            auto pressed = hit.and_then([&](const CRhinoGumballPickResult& pick) { return capture(gumball_, pick, viewport, pointer, snappy, true); });
            const bool menu = pressed && pressed->pick.m_gumball_mode == gb_mode_menu;
            const bool ready = pressed && !menu && getter.configure(guide_for(*pressed));
            drag_.press = menu || ready ? std::move(pressed) : std::nullopt;
            const auto announce = [&] {
                const Press& held = *drag_.press;
                const auto rest = result_of(held.baseline, Pose{.frame = held.baseline}, prior_, held, drag_settings(held.handle).m_bRelocateGumball);
                return drag_.update(rest).transform_error([&](values::Rhino_error error) {
                    drag_.press.reset();
                    getter.ClearConstraints();
                    return error;
                });
            };
            return ready && announce();
        };
        const auto started = resume_ || drag_.busy ? std::nullopt : std::optional{start()};
        std::ranges::for_each(started, [&getter](bool numeric) { getter.AcceptNumber(numeric); });
    }

    auto on_move(CRhinoViewport& viewport, const widgets::Pointer& pointer) -> std::expected<std::optional<widgets::Movement>, values::Rhino_error> override {
        const auto solve = [&](const Press& held, const Handle& handle) {
            const auto settings = drag_settings(handle);
            const auto numeric = pointer.typed.transform([&](double number) { return handle.number(number); });
            const auto constraint = numeric.transform([](double number) { return std::abs(number); }).or_else([&] { return held.constraint; });
            auto pose = !held.travelled && numeric ? std::expected<Pose, values::Rhino_error>{exact(held, handle, held.scale_mode(settings), *numeric)}
                                                   : projected(held, handle, pointer, settings, *drag_.steps, constraint);
            return std::move(pose).and_then([&](Pose&& taken) {
                return accept(std::move(taken), settings.m_bRelocateGumball, handle).transform([](const rhino_gumball_drag& result) {
                    return std::optional{widgets::Movement{.xform = std::bit_cast<ON_Xform>(result.xform)}};
                });
            });
        };
        const auto move = [&](Press& held) {
            return require(!drag_.busy && held.viewport == viewport.RuntimeSerialNumber(), values::Rhino_error::declined).and_then([&] {
                held.travelled = held.travelled || (!pointer.typed && widgets::past_grip_threshold(held.screen, viewport, pointer));
                const auto handle = held.sample(pointer.modifiers);
                const bool started = handle.action != rhino_gumball_action_rest && (held.travelled || (pointer.typed && handle.accepts_number()));
                return started ? solve(held, handle) : std::expected<std::optional<widgets::Movement>, values::Rhino_error>{};
            });
        };
        const auto idle = [&] {
            hover(viewport, pointer);
            return std::expected<std::optional<widgets::Movement>, values::Rhino_error>{};
        };
        return drag_.press ? move(*drag_.press) : idle();
    }

    auto run(std::uint32_t serial, std::optional<ON_wString>& command) -> std::expected<rhino_gumball_drag, values::Rhino_error> {
        return widgets::first_answer([&] {
            const auto step =
                values::open_document(serial).and_then([&](const CRhinoDoc&) { return widgets::Defined_drag::run(*this, serial, resume_); }).and_then([&](const widgets::Drag_result& ended) {
                    return finish(ended, serial, command);
                });
            return step && !*step ? std::nullopt : std::optional{step.transform([](const std::optional<rhino_gumball_drag>& result) { return *result; })};
        });
    }

private:
    auto finish(const widgets::Drag_result& answer, std::uint32_t serial, std::optional<ON_wString>& command) -> std::expected<std::optional<rhino_gumball_drag>, values::Rhino_error> {
        const auto rest = [&] {
            const auto shown = viewport::viewport_of(drag_.scope, serial);
            const auto id = !ON_UuidIsNil(menu_viewport_) ? menu_viewport_ : shown.transform(&CRhinoViewport::ViewportId).value_or(ON_nil_uuid);
            auto result = result_of(drag_.base.m_frame, Pose{.frame = gumball_.m_frame}, prior_, std::nullopt, false);
            result.viewport = std::bit_cast<rhino_uuid>(id);
            return result;
        };
        const auto rearm = [this] {
            drag_.press.reset();
            resume_.reset();
            hover_ = {};
            return std::optional<rhino_gumball_drag>{};
        };
        const auto release = [&](Press& held, const CRhinoViewport& viewport) -> std::expected<std::optional<rhino_gumball_drag>, values::Rhino_error> {
            const auto number = answer.number.transform([&](double value) { return held.handle.number(value); });
            const auto constrain = [&](double value) {
                const auto distance = std::abs(value);
                held.constraint = distance > 0.0 ? std::optional{distance} : std::nullopt;
                resume_ = guide_for(held);
                return std::optional<rhino_gumball_drag>{};
            };
            const auto apply = [&](double value) -> std::expected<std::optional<rhino_gumball_drag>, values::Rhino_error> {
                auto handle = held.handle;
                handle.copy = held.copy_requested;
                const auto settings = drag_settings(handle);
                return accept(exact(held, handle, held.scale_mode(settings), value), settings.m_bRelocateGumball, handle);
            };
            const auto entered = [&] {
                const auto requested = number ? std::expected<std::optional<double>, values::Rhino_error>{number} : enter(serial, viewport);
                return requested.and_then([&](std::optional<double> value) { return value ? apply(*value) : rearm(); });
            };
            return !held.travelled ? (held.handle.accepts_number() ? entered() : rearm())
                   : number        ? constrain(*number)
                                   : require(answer.transform && held.accepted, values::Rhino_error::declined).transform([&] { return std::optional{held.accepted->result}; });
        };
        const auto resume = [&] {
            const auto captured = drag_.press.and_then([&](const Press& held) {
                return viewport::viewport_of(held.viewport, serial).and_then([&](CRhinoViewport& viewport) {
                    const bool same = viewport.ViewportId() == held.id && (answer.result != CRhinoGet::point || answer.viewport == held.viewport);
                    return borrowed(same ? &viewport : nullptr);
                });
            });
            return !captured                                          ? require(!drag_.press, values::Rhino_error::declined).transform([] static { return std::optional<rhino_gumball_drag>{}; })
                   : drag_.press->pick.m_gumball_mode == gb_mode_menu ? choose(*captured, command).transform(rearm)
                                                                      : release(*drag_.press, *captured);
        };
        return answer.result == CRhinoGet::nothing                                                     ? std::expected<std::optional<rhino_gumball_drag>, values::Rhino_error>{rest()}
               : std::ranges::contains(std::array{CRhinoGet::point, CRhinoGet::number}, answer.result) ? resume()
                                                                                                       : std::unexpected{widgets::refusal_of(answer.command)};
    }

    auto guide_for(const Press& held) const -> widgets::Guide {
        const auto& center = held.baseline.Center();
        const bool snaps =
            drag_.steps->object_snap == rhino_gumball_object_snap_host ? held.snappy || held.pick.m_gumball_mode == gb_mode_translatefree : drag_.steps->object_snap == rhino_gumball_object_snap_on;
        const auto flags = static_cast<rhino_drag_flags>((snaps ? rhino_drag_flags_object_snap : rhino_drag_flags_none) | rhino_drag_flags_ortho);
        return {
            .constraint = constraint_of(held.pick, held.snappy),
            .base = center,
            .construction_points = {center},
            .previews = {drag_.subjects.begin(), drag_.subjects.end()},
            .drag_flags = flags,
            .viewport = held.viewport,
            .anchor = held.anchor
        };
    }

    auto drag_settings(const Handle& handle) const -> CRhinoGumballDragSettings {
        CRhinoGumballDragSettings settings;
        settings.m_bSnappingEnabled = handle.shift;
        settings.m_scale_mode = drag_.press->scaling(handle) ? handle.axis + 1 : settings.m_scale_mode;
        settings.m_bRelocateGumball = relocating_ || (drag_.press->pick.m_gumball_mode == gb_mode_translatefree && gumball_.m_appearance.m_nEnableFreeTranslate == 2);
        return settings;
    }

    auto accept(Pose pose, bool relocating, const Handle& handle) -> std::expected<rhino_gumball_drag, values::Rhino_error> {
        const ON_Xform total = pose.delta * prior_;
        return require(pose.frame.IsValid() && pose.delta.IsValid() && total.IsValid() && total.IsAffine(), values::Rhino_error::declined).and_then([&] {
            return drag_.accept(std::move(pose), prior_, relocating, handle);
        });
    }

    auto enter(std::uint32_t serial, const CRhinoViewport& viewport) const -> std::expected<std::optional<double>, values::Rhino_error> {
        const auto space = space_in(viewport);
        CRhinoGetString getter;
        getter.SetDocument(serial);
        getter.SetCommandPrompt(drag_.prompt.IsEmpty() ? getter.CommandPrompt() : drag_.prompt);
        getter.AcceptNothing();
        const auto ended = getter.GetLiteralString();
        const auto read = [&] {
            ON_wString text = getter.String();
            text.TrimLeftAndRight();
            return values::open_document(serial)
                .and_then([&](const CRhinoDoc& document) { return parsed(text, *drag_.press, values::units_in(document, space).m_unit_system); })
                .transform([this](double number) { return std::optional{drag_.press->handle.number(number, ON::AngleUnitSystem::Radians)}; });
        };
        return ended == CRhinoGet::string    ? read()
               : ended == CRhinoGet::nothing ? std::expected<std::optional<double>, values::Rhino_error>{}
                                             : std::expected<std::optional<double>, values::Rhino_error>{std::unexpect, widgets::refusal_of(getter.CommandResult())};
    }

    auto choose(const CRhinoViewport& viewport, std::optional<ON_wString>& command) -> std::expected<void, values::Rhino_error> {
        const auto serial = viewport.RuntimeSerialNumber();
        const ON_UUID id = viewport.ViewportId();
        ON_2iPoint point{};
        const auto* const view = viewport.ParentView();
        const auto flags = std::to_underlying(drag_.steps->menu);
        const auto item = flags != 0U && view != nullptr && gumball_.GetPopUpMenuPoint(viewport, point) ? CRhinoGumballPopUpMenu::ShowPopUpMenu(view->GetSafeHwnd(), point, flags) : gb_menu_nothing;
        const auto apply = [&](const CRhinoViewport& sampled) {
            const auto alignment = [&](std::optional<ON_Plane> plane) {
                return realigned(gumball_.m_frame, drag_.subjects, sampled, plane, drag_.scale_axes).transform([&](CRhinoGumballFrame frame) { gumball_.m_frame = std::move(frame); });
            };
            const auto object = [&] { return alignment(drag_.subjects.empty() ? std::optional{drag_.base.m_frame.m_plane} : std::nullopt); };
            const auto reset_frame = [&] {
                gumball_ = drag_.base;
                return std::expected<void, values::Rhino_error>{};
            };
            const auto set_snapping = [&] {
                drag_.steps->style = item == gb_menu_snappyon ? rhino_gumball_drag_style_snappy : rhino_gumball_drag_style_smooth;
                return std::expected<void, values::Rhino_error>{};
            };
            const auto host = [&] { return require(CRhinoGumballPopUpMenu::RespondToPopUpMenuItem(item), values::Rhino_error::declined); };
            return item == gb_menu_align_to_object                                                               ? object()
                   : item == gb_menu_align_to_cplane                                                             ? alignment(sampled.ConstructionPlane().m_plane)
                   : item == gb_menu_align_to_world                                                              ? alignment(ON_Plane::World_xy)
                   : item == gb_menu_align_to_view                                                               ? plane_in(rhino_gumball_basis_view, sampled, {}).and_then(alignment)
                   : item == gb_menu_reset                                                                       ? reset_frame()
                   : item == gb_menu_snappyon || item == gb_menu_snappyoff                                       ? set_snapping()
                   : item == gb_menu_drag_ratio || item == gb_menu_drag_ratio_popup || item == gb_menu_autoreset ? host()
                                                                                                                 : std::expected<void, values::Rhino_error>{};
        };
        const auto scripted = [] static {
            ON_wString label;
            return CRhinoGumballPopUpMenu::GetCommandLineString(label) ? std::optional{std::move(label)} : std::nullopt;
        };
        const auto admitted = [&] {
            const auto live = viewport::viewport_of(serial).and_then([&](CRhinoViewport& shown) { return borrowed(shown.ViewportId() == id ? &shown : nullptr); });
            return present(live, values::Rhino_error::declined).and_then(apply).transform([&] {
                relocating_ = item == gb_menu_relocate;
                menu_viewport_ = id;
                std::ranges::for_each(scripted(), [&command](ON_wString& text) { command.emplace(std::move(text)); });
            });
        };
        const auto choice = static_cast<std::uint32_t>(item);
        return std::has_single_bit(choice) && (flags & choice) != 0U ? admitted() : std::expected<void, values::Rhino_error>{};
    }

    auto hover(const CRhinoViewport& viewport, const widgets::Pointer& pointer) -> void {
        const auto hit = drag_.eligible(viewport) ? picked(gumball_, viewport, pointer) : std::nullopt;
        const Hover next = hit ? Hover{.mode = hit->m_gumball_mode, .viewport = viewport.RuntimeSerialNumber(), .edge = hit->m_uvn_extraordinary_index} : Hover{};
        const Hover prior = std::exchange(hover_, next);
        const auto stale = [&](unsigned int serial) {
            return prior != next ? viewport::viewport_of(serial).and_then([](const CRhinoViewport& shown) { return borrowed(shown.ParentView()); }) : std::nullopt;
        };
        const auto before = stale(prior.viewport);
        const auto redrawn = before.transform([](CRhinoView& view) {
            const auto serial = view.RuntimeSerialNumber();
            view.Redraw();
            return serial;
        });
        auto after = stale(next.viewport) | std::views::filter([redrawn](const CRhinoView& view) { return view.RuntimeSerialNumber() != redrawn; });
        std::ranges::for_each(after, [](CRhinoView& view) { view.Redraw(); });
    }

    Drag& drag_;
    CRhinoGumball gumball_;
    ON_Xform prior_;
    ON_UUID menu_viewport_{};
    Hover hover_{};
    std::optional<widgets::Guide> resume_{};
    bool relocating_{};
};

class Whole_dragger final : public CRhinoGumballDragger {
public:
    Whole_dragger(CRhinoGumballDisplayConduit& conduit, Drag& drag)
        : CRhinoGumballDragger{conduit}, drag_{drag} {}

    auto OnMouseDown(CRhinoViewport& viewport, UINT keys, const ON_3dPoint& point, const ON_2iPoint* screen) -> void override {
        values::contain([&] {
            const auto start = [&] {
                drag_.press.reset();
                CRhinoGumballDragger::OnMouseDown(viewport, keys, point, screen);
                return widgets::pointer_at(viewport, point, *this, widgets::Clock::now(), borrowed(screen)).transform([&](const widgets::Pointer& pointer) {
                    const bool snappy = CRhinoGumballAppearance::default_bSnappy;
                    last_ = viewport.RuntimeSerialNumber();
                    drag_.press = capture(m_dc.BaseGumball(), m_dc.m_pick_result, viewport, pointer, snappy, false);
                });
            };
            return !drag_.busy && eligible(viewport) ? start() : std::expected<void, values::Rhino_error>{};
        });
    }

    auto OnMouseMove(CRhinoViewport& viewport, UINT, const ON_3dPoint& point, const ON_2iPoint* screen) -> void override {
        values::contain([&] {
            last_ = drag_.busy ? last_ : viewport.RuntimeSerialNumber();
            return !drag_.busy && drag_.press && eligible(viewport) ? update(viewport, point, borrowed(screen), widgets::Clock::now())
                                                                    : std::expected<rhino_gumball_drag, values::Rhino_error>{std::unexpected{values::Rhino_error::declined}};
        });
    }

    auto DynamicDraw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& point) -> void override {
        values::contain([&] {
            auto available = borrowed(pipeline.GetRhinoVP()) | std::views::filter([this](const CRhinoViewport& port) { return eligible(port); });
            std::ranges::for_each(available, [&](const CRhinoViewport&) {
                CRhinoGumballDragger::DynamicDraw(pipeline, point);
                std::ranges::for_each(drag_.press, [&](const Press&) {
                    const auto& transform = m_dc.m_drag_settings.m_bRelocateGumball ? m_dc.PreTransform() : m_dc.TotalTransform();
                    const auto previews = transform.IsIdentity() ? std::span<const CRhinoObjRef>{} : drag_.subjects;
                    const auto object_of = [](const CRhinoObjRef& held) { return borrowed(held.GeometryComponentIndex() == ON_COMPONENT_INDEX::UnsetComponentIndex ? held.Object() : nullptr); };
                    std::ranges::for_each(previews | std::views::transform(object_of) | std::views::join, [&](const CRhinoObject& object) { pipeline.DrawObject(&object, &transform); });
                    drag_.draw(pipeline);
                });
            });
        });
    }

    auto ended() -> std::expected<rhino_gumball_drag, values::Rhino_error> {
        const auto result = DragGumball();
        const auto shown = viewport::viewport_of(last_);
        return require(result == CRhinoGet::point, widgets::refusal_of(CommandResult())).and_then([&] {
            const ON_2iPoint screen = Point2d();
            const bool serves = shown && borrowed(View()).transform([&](CRhinoView& view) { return shown->ParentView() == &view; }).value_or(screen == ON_2iPoint::Unset);
            return require(drag_.press && drag_.press->viewport == last_ && serves, values::Rhino_error::declined).and_then([&] {
                return update(*shown, Point(), screen, widgets::Clock::now(), true);
            });
        });
    }

private:
    auto eligible(const CRhinoViewport& viewport) const -> bool { return (!drag_.press || drag_.press->viewport == viewport.RuntimeSerialNumber()) && drag_.eligible(viewport); }

    auto update(const CRhinoViewport& viewport, const ON_3dPoint& point, std::optional<const ON_2iPoint&> screen, widgets::Clock::time_point at, bool released = false)
        -> std::expected<rhino_gumball_drag, values::Rhino_error> {
        drag_.busy = true;
        const boost::scope::scope_exit resumed{[this] noexcept { drag_.busy = false; }};
        auto& held = *drag_.press;
        const auto previous = held.accepted.and_then([](const Accepted& accepted) { return borrowed(accepted.pointer ? &*accepted.pointer : nullptr); });
        const bool unmoved = screen && *screen == ON_2iPoint::Unset && previous && previous->point == point;
        const auto resampled = [&] {
            auto prior = previous->sampled(NSApp.currentEvent, *this);
            prior.at = at;
            return prior;
        };
        auto sampled = unmoved ? resampled() : widgets::pointer_at(viewport, point, *this, at, screen);
        return std::move(sampled).and_then([&](widgets::Pointer pointer) {
            pointer.pressure = pointer.pressure.or_else([&] { return released && previous ? previous->pressure : std::nullopt; });
            const auto handle = held.sample(pointer.modifiers);
            const auto resample = [&] {
                const auto prior = m_dc.m_drag_settings;
                m_dc.CheckShiftAndControlKeys();
                return require(m_dc.UpdateGumball(pointer.point, pointer.ray), values::Rhino_error::declined)
                    .and_then([&] {
                        const auto plane = viewport.ConstructionPlane().m_plane;
                        return drag_.accept(reading(), m_dc.PreTransform(), m_dc.m_drag_settings.m_bRelocateGumball, handle, pointer).transform([&](const rhino_gumball_drag& result) {
                            RhinoApp().SetStatusBarPointPane(pointer.point, &plane);
                            std::ranges::for_each(held.accepted->pane, &widgets::Pane::show);
                            return result;
                        });
                    })
                    .transform_error([&](values::Rhino_error error) {
                        m_dc.m_drag_settings = prior;
                        const bool restored = m_dc.UpdateGumball(held.accepted ? held.accepted->pose.frame : held.baseline);
                        drag_.status = all(drag_.status, require(restored, values::Rhino_error::failed));
                        return drag_.status ? error : drag_.status.error();
                    });
            };
            const bool cached = previous && handle.copy == held.handle.copy && previous->same_input(pointer);
            return cached ? std::expected<rhino_gumball_drag, values::Rhino_error>{held.accepted->result} : resample();
        });
    }

    auto reading() const -> Pose {
        const auto& frame = m_dc.Gumball().m_frame;
        const auto& settings = m_dc.m_drag_settings;
        const bool turn = drag_.press->handle.action == rhino_gumball_action_rotate;
        const double radians = turn ? CRhinoGumballFrame::StatusValue(drag_.press->baseline, frame, settings.m_scale_mode, drag_.press->pick.m_gumball_mode) : 0.0;
        return {
            .frame = frame,
            .delta = m_dc.GumballTransform(),
            .radians = radians,
            .factors = drag_.press->handle.action == rhino_gumball_action_scale ? factors_of(drag_.press->baseline, m_dc.GumballTransform()) : ON_3dVector{1.0, 1.0, 1.0}
        };
    }

    Drag& drag_;
    unsigned int last_{};
};

}

// --- [DRAGS]

auto pane_of(const CRhinoGumballFrame& base, const CRhinoGumballFrame& frame, int scale_mode, const CRhinoGumballPickResult& pick) -> std::optional<widgets::Pane> {
    return handle_of(base, pick).and_then([&](const Handle& handle) {
        ON_Xform delta = ON_Xform::IdentityTransformation;
        const bool scaled = handle.action == rhino_gumball_action_scale;
        const bool solved = !scaled || CRhinoGumballFrame::GetXform(base, frame, scale_mode, delta);
        const double radians = handle.action == rhino_gumball_action_rotate ? CRhinoGumballFrame::StatusValue(base, frame, scale_mode, pick.m_gumball_mode) : 0.0;
        return solved ? readout(handle, frame.Center() - base.Center(), factors_of(base, delta), radians) : std::nullopt;
    });
}

auto Drag::run(std::uint32_t serial, rhino_rows command_text) -> std::expected<rhino_gumball_drag, values::Rhino_error> {
    std::optional<ON_wString> command;
    const auto shown = [&](CRhinoDisplayConduit& conduit, std::invocable auto drag) {
        std::ranges::for_each(viewport::viewport_of(scope, serial), [&](const CRhinoViewport& port) {
            conduit.EnableConstantBinding(false);
            conduit.Bind(port);
        });
        const boost::scope::scope_exit disabled{[&] noexcept {
            values::contain([&] { conduit.Disable(); });
            values::contain([&] { return values::open_document(serial).transform([](CRhinoDoc& document) { document.Redraw(); }); });
        }};
        conduit.Enable(serial);
        const auto monitor = widgets::monitor_of(NSEventMaskFlagsChanged, [this](NSEvent* event, widgets::Clock::time_point) {
            option((event.modifierFlags & NSEventModifierFlagOption) != 0U);
            return false;
        });
        return std::invoke(drag);
    };
    const auto stepped = [&] {
        Dragger dragger{*this};
        return shown(dragger, [&] { return dragger.run(serial, command); });
    };
    const auto whole = [&] {
        CRhinoGumballDisplayConduit conduit{base.ActiveSpace()};
        return require(conduit.SetBaseGumball(base) && (!pre_transform || conduit.SetPreTransform(*pre_transform)), values::Rhino_error::declined).and_then([&] {
            conduit.EnableGumballDraw(true);
            return shown(conduit, [&] {
                Whole_dragger getter{conduit, *this};
                getter.SetDocument(serial);
                getter.SetCommandPrompt(prompt);
                return getter.ended();
            });
        });
    };
    const auto outcome = steps ? stepped() : whole();
    return status.and_then([&outcome] { return outcome; }).and_then([&](const rhino_gumball_drag& ended) { return values::answer_texts(command_text, command).transform([&ended] { return ended; }); });
}

namespace {

auto set_directions(CRhinoGumballFrame& frame, const rhino_gumball_uvn& directions) -> std::expected<void, values::Rhino_error> {
    return require(directions.active_edge == -1 || (directions.active_edge >= 0 && std::cmp_less(directions.active_edge, directions.edge_count)), values::Rhino_error::invalid)
        .and_then([&] { return values::elements_of(directions.edges, directions.edge_count); })
        .and_then([](std::span<const rhino_vector> edges) static { return values::simple_array_of(edges, vector_of); })
        .and_then([&](const ON_SimpleArray<ON_3dVector>& edges) {
            const bool compass_set =
                frame.SetUvnDirections(vector_of(directions.east), vector_of(directions.west), vector_of(directions.north), vector_of(directions.south), vector_of(directions.normal));
            const bool extraordinary = frame.SetUvnExtraordinaryDirections(edges);
            return require((compass_set || extraordinary) && (extraordinary == (edges.Count() > 0)), values::Rhino_error::invalid);
        })
        .transform([&] { frame.SetActiveUvnExtraordinaryDirection(directions.active_edge); });
}

auto appearance_of(const rhino_gumball_appearance& requested, bool uvn, bool menu) -> std::expected<CRhinoGumballAppearance, values::Rhino_error> {
    return require(states_one_axis(requested.extend_axes) && requested.cut_axes <= all_axes, values::Rhino_error::invalid)
        .and_then([&requested] { return values::flag_set_of(requested.controls); })
        .transform([&](rhino_gumball_control_flags stated) {
            const std::uint32_t shown = std::to_underlying(stated) & (uvn ? uvn_controls : ~0U);
            CRhinoGumballAppearance appearance;
            std::ranges::for_each(controls, [&](const auto& row) { appearance.*row.decoded = (shown & std::to_underlying(row.encoded)) != 0U; });
            appearance.m_bEnableMenu = appearance.m_bEnableMenu && menu;
            appearance.m_iCutAxis = static_cast<std::int8_t>(uvn ? 0U : requested.cut_axes);
            appearance.m_iExtendAxis = axis_of(uvn ? 0U : requested.extend_axes);
            appearance.m_nEnableFreeTranslate = requested.free_translate;
            appearance.m_colors.m_xcolor = values::color_of(requested.x_axis_color);
            appearance.m_colors.m_ycolor = values::color_of(requested.y_axis_color);
            appearance.m_colors.m_zcolor = values::color_of(requested.z_axis_color);
            appearance.m_colors.m_menubuttoncolor = values::color_of(requested.menu_ball_color);
            appearance.m_sizes.m_gumball_radius = requested.sizes.radius;
            appearance.m_sizes.m_gumball_tip_length = requested.sizes.tip_length;
            appearance.m_sizes.m_gumball_tip_width = requested.sizes.tip_width;
            appearance.m_sizes.m_gumball_tail_size = requested.sizes.scale_handle_size;
            appearance.m_sizes.m_gumball_ptran_dist = requested.sizes.plane_location;
            appearance.m_sizes.m_gumball_ptran_size = requested.sizes.plane_size;
            appearance.m_sizes.m_axis_thickness = requested.sizes.axis_thickness;
            appearance.m_sizes.m_arc_thickness = requested.sizes.arc_thickness;
            appearance.m_sizes.m_menu_dist = requested.sizes.menu_ball_location;
            appearance.m_sizes.m_menu_size = requested.sizes.menu_ball_size;
            appearance.m_sizes.m_gumball_ptran_angle = requested.sizes.plane_visibility_angle;
            appearance.m_sizes.m_extrude_ball_size = requested.sizes.extrude_ball_size;
            appearance.SetIsUvnGumball(uvn);
            return appearance;
        });
}

auto steps_of(const rhino_gumball_steps& stated) -> std::expected<rhino_gumball_steps, values::Rhino_error> {
    return require(std::ranges::all_of(std::array{stated.move, stated.turn, stated.scale}, [](double step) static { return ON_IsValid(step) && step >= 0.0; }), values::Rhino_error::out_of_range)
        .and_then([&] { return all(values::flag_set_of(stated.menu), values::enumerator_of(stated.object_snap), values::enumerator_of(stated.style)); })
        .transform([&] { return stated; });
}

}

extern "C" rhino_status rhino_gumball_drag_run(const rhino_gumball* gumball, rhino_gumball_drag* drag, rhino_rows command_text) noexcept {
    return values::boundary(
        borrowed(drag),
        [command_text](const rhino_gumball& requested) {
            return values::open_document(requested.document).and_then([&](CRhinoDoc& document) {
                const auto uvn = borrowed(requested.uvn);
                const auto stepped = borrowed(requested.steps);
                const auto directed = [&](CRhinoGumballFrame frame) { return (uvn ? set_directions(frame, *uvn) : all<values::Rhino_error>()).transform([&] { return std::move(frame); }); };
                const auto run = [&](CRhinoGumballAppearance appearance,
                                     std::optional<rhino_gumball_steps> steps,
                                     std::optional<ON_Xform> before,
                                     ON_wString prompt,
                                     CRhinoGumballFrame frame,
                                     const std::vector<CRhinoObjRef>& objects,
                                     std::optional<const CRhinoViewport&> viewport) {
                    return require(requested.scale_axes <= all_axes && (steps || !uvn), values::Rhino_error::invalid)
                        .and_then([&] { return require(!document.IsHeadless(), values::Rhino_error::unsupported); })
                        .and_then([&] { return placement_of(document, viewport, objects); })
                        .and_then([&](Placement placement) {
                            return measure_scale(frame, placement.tolerance, objects, requested.measure_scale ? requested.scale_axes : 0U).and_then([&] {
                                frame.m_iExtendAxis = uvn ? axis_of(0U) : frame.m_iExtendAxis >= 0 ? frame.m_iExtendAxis : appearance.m_iExtendAxis;
                                const bool restricted = placement.restricted || !ON_UuidIsNil(std::bit_cast<ON_UUID>(requested.viewport));
                                Drag interaction{
                                    .base = CRhinoGumball{placement.space},
                                    .subjects = objects,
                                    .steps = steps,
                                    .pre_transform = before,
                                    .prompt = std::move(prompt),
                                    .preview = requested.preview,
                                    .scope = restricted && viewport ? viewport->RuntimeSerialNumber() : 0U,
                                    .scale_axes = requested.scale_axes,
                                    .geometry_actions = requested.geometry_actions
                                };
                                interaction.base.m_frame = std::move(frame);
                                interaction.base.m_appearance = std::move(appearance);
                                return interaction.run(requested.document, command_text);
                            });
                        });
                };
                return build_from(run,
                    appearance_of(requested.appearance, uvn.has_value(), stepped && stepped->menu != rhino_gumball_menu_flags_none),
                    decode_optional(stepped, steps_of),
                    decode_optional(borrowed(requested.pre_transform), [](const rhino_xform& raw) { return values::check(std::bit_cast<ON_Xform>(raw)); }),
                    values::terminated_text(requested.prompt),
                    frame_of(requested.frame).and_then(directed),
                    values::elements_of(requested.objects, requested.object_count).and_then(std::bind_front(subjects_of, requested.document)),
                    viewport_for(document, requested.viewport));
            });
        },
        borrowed(gumball));
}

}
