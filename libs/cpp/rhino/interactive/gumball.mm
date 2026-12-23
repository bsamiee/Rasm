#include "rhino/interactive/gumball.h"

#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <bit>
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

#include "rhino/interactive/gestures/handles.hpp"
#include "rhino/interactive/gumball.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/geometry.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"

namespace rhino::interactive::gumball {

// --- [VALUES] --------------------------------------------------------------------------

namespace {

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

constexpr std::uint32_t all_axes = (1U << static_cast<unsigned>(axes)) - 1U;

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

}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SUBJECTS]

namespace {

auto viewport_for(const CRhinoDoc& document, const rhino_uuid& id) -> std::expected<std::optional<const CRhinoViewport&>, values::Rhino_error> {
    const auto viewport_id = std::bit_cast<ON_UUID>(id);
    return ON_UuidIsNil(viewport_id) ? std::expected<std::optional<const CRhinoViewport&>, values::Rhino_error>{values::borrowed(document.ActiveView()).and_then([](const CRhinoView& view) static {
        return std::optional<const CRhinoViewport&>{view.ActiveViewport()};
    })}
                                     : values::present(CRhinoViewport::FromViewportId(viewport_id), values::Rhino_error::missing).and_then([&](const CRhinoViewport& viewport) {
                                           return values::require(viewport.DocumentRuntimeSerialNumber() == document.RuntimeSerialNumber(), values::Rhino_error::mismatched).transform([&] {
                                               return std::optional<const CRhinoViewport&>{viewport};
                                           });
                                       });
}

auto subjects_of(std::uint32_t document, std::ranges::input_range auto&& targets) -> std::expected<std::vector<CRhinoObjRef>, values::Rhino_error> {
    return values::traverse(std::forward<decltype(targets)>(targets), [document](const rhino_gumball_subject& subject) {
        const auto& target = subject.target;
        return values::require(target.object.document == document, values::Rhino_error::mismatched).and_then([&] {
            return values::build_from(
                [&](const CRhinoObject& object, ON_COMPONENT_INDEX component) {
                    const bool live = !object.IsDeleted() && (subject.runtime_serial == 0U || object.RuntimeSerialNumber() == subject.runtime_serial);
                    return values::require(live, values::Rhino_error::missing).and_then([&] {
                        const auto reference = values::reference_to(object, component);
                        const auto* const part = component.IsSet() ? reference.Geometry() : nullptr;
                        return values::require(component.m_type == ON_COMPONENT_INDEX::no_type || (part != nullptr && part != object.Geometry()), values::Rhino_error::unsupported).transform([&] {
                            return reference;
                        });
                    });
                },
                values::object_of(target.object),
                values::component_index_of(target.component));
        });
    });
}

auto whole_objects(std::uint32_t document, std::span<const rhino_uuid> ids) {
    return ids | std::views::transform([document](rhino_uuid id) {
        return rhino_gumball_subject{
            .target = {.object = {.document = document, .id = id}, .component = std::bit_cast<rhino_component_index>(ON_COMPONENT_INDEX::UnsetComponentIndex)}, .runtime_serial = 0U
        };
    });
}

auto space_of(const CRhinoDoc& document, std::optional<const CRhinoViewport&> viewport, std::span<const CRhinoObjRef> subjects) -> std::expected<ON::active_space, values::Rhino_error> {
    const auto* const first = subjects.empty() ? nullptr : subjects.front().Object();
    const auto space = viewport           ? (viewport->IsPageViewMainViewport() ? ON::active_space::page_space : ON::active_space::model_space)
                       : first != nullptr ? first->Attributes().m_space
                                          : document.ActiveSpace();
    return values::each(subjects, [space, viewport](const CRhinoObjRef& reference) {
        return values::present(reference.Object(), values::Rhino_error::missing).and_then([&](const CRhinoObject& object) {
            const auto& attributes = object.Attributes();
            return values::require(!object.IsDeleted() && attributes.m_space == space && (ON_UuidIsNil(attributes.m_viewport_id) || (viewport && attributes.m_viewport_id == viewport->ViewportId())),
                values::Rhino_error::mismatched);
        });
    }).transform([space] { return space; });
}

auto tolerance_in(const CRhinoDoc& document, ON::active_space space) -> double {
    return (space == ON::active_space::page_space ? document.Properties().PageUnitsAndTolerances() : document.Properties().ModelUnitsAndTolerances()).m_absolute_tolerance;
}

auto box_in(std::span<const CRhinoObjRef> subjects, const ON_Plane& plane) -> std::expected<ON_BoundingBox, values::Rhino_error> {
    ON_Xform to_plane;
    ON_BoundingBox bounds = ON_BoundingBox::EmptyBoundingBox;
    return values::require(to_plane.ChangeBasis(ON_Plane::World_xy, plane), values::Rhino_error::invalid)
        .and_then([&] {
            return values::each(subjects, [&](const CRhinoObjRef& subject) {
                const auto* const object = subject.Object();
                ON_BoundingBox box;
                return values::require(object != nullptr && !object->IsDeleted(), values::Rhino_error::missing).and_then([&] {
                    const auto component = [&] {
                        const auto* const geometry = subject.Geometry();
                        return geometry != nullptr && geometry->GetTightBoundingBox(box, false, &to_plane);
                    };
                    const bool measured = subject.GeometryComponentIndex().IsSet() ? component() : object->GetTightBoundingBox(box, false, &to_plane);
                    return values::require(measured && box.IsValid() && bounds.Union(box), values::Rhino_error::declined);
                });
            });
        })
        .transform([&] { return bounds; });
}

// --- [FRAMES]

constexpr auto vector_of = [](const rhino_vector& vector) static noexcept { return std::bit_cast<ON_3dVector>(vector); };

auto frame_of(const rhino_gumball_frame& requested) -> std::expected<CRhinoGumballFrame, values::Rhino_error> {
    const auto distance = vector_of(requested.scale_grip_distance);
    return values::require(requested.scale_mode >= 0 && requested.scale_mode <= axes + 1 && requested.reserved <= static_cast<std::uint32_t>(axes) && distance.IsValid(), values::Rhino_error::invalid)
        .and_then([&] { return values::plane_of(requested.plane); })
        .and_then([&](const ON_Plane& plane) { return values::filled(CRhinoGumballFrame{}, values::Rhino_error::invalid, [&](CRhinoGumballFrame& frame) { return frame.SetFromPlane(plane); }); })
        .transform([&](CRhinoGumballFrame frame) {
            frame.m_scale_grip_distance = distance;
            frame.m_scale_mode = requested.scale_mode;
            frame.m_iExtendAxis = static_cast<signed char>(static_cast<int>(requested.reserved) - 1);
            return frame;
        });
}

template <typename Kind>
auto kind_of(const CRhinoObjRef& subject) -> std::optional<const Kind&> {
    const auto* const geometry = subject.Geometry();
    const ON_Object* const source = std::derived_from<Kind, CRhinoObject> ? (subject.GeometryComponentIndex().IsSet() ? nullptr : static_cast<const ON_Object*>(subject.Object()))
                                    : std::same_as<Kind, ON_PlaneSurface> ? ON_ClippingPlaneSurface::Cast(geometry)
                                                                          : geometry;
    return values::borrowed(Kind::Cast(source));
}

template <typename Kind, typename... Tolerance>
auto initialize(CRhinoGumballFrame& frame, const CRhinoObjRef& subject, double tolerance, bool (CRhinoGumballFrame::*set)(const Kind&, Tolerance...)) -> bool {
    const auto kind = kind_of<Kind>(subject);
    return kind && (frame.*set)(*kind, static_cast<Tolerance>(tolerance)...);
}

template <typename Kind, typename... Tolerance>
auto measure(CRhinoGumballFrame& frame, const CRhinoObjRef& subject, double tolerance, bool (CRhinoGumballFrame::*set)(const ON_Plane&, const Kind&, Tolerance...)) -> bool {
    const auto kind = kind_of<Kind>(subject);
    return kind && (frame.*set)(ON_Plane{frame.m_plane}, *kind, static_cast<Tolerance>(tolerance)...);
}

auto size_frame(CRhinoGumballFrame& frame, std::span<const CRhinoObjRef> subjects, double tolerance, const ON_BoundingBox& bounds, std::uint32_t derive) -> std::expected<void, values::Rhino_error> {
    const auto authored = frame.m_scale_grip_distance;
    const bool sized =
        derive == 0U || subjects.empty()
        || (subjects.size() == 1U
            && std::apply(
                [&](auto... methods) {
                    return measure(frame, subjects.front(), tolerance, &CRhinoGumballFrame::SetScaleFromAnnotation) || (... || measure(frame, subjects.front(), tolerance, methods.second));
                },
                geometry_frames))
        || frame.SetScaleFromBoundingBox(ON_Plane{frame.m_plane}, bounds);
    return values::require(sized, values::Rhino_error::declined).transform([&] {
        std::ranges::for_each(std::views::indices(axes),
            [&](int axis) { frame.m_scale_grip_distance[axis] = (derive & (1U << static_cast<unsigned>(axis))) == 0U ? authored[axis] : frame.m_scale_grip_distance[axis]; });
    });
}

auto subject_basis(const CRhinoObjRef& subject) -> ON_Plane {
    return values::borrowed(subject.Object())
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
        return values::present(viewport, values::Rhino_error::missing).and_then([](const CRhinoViewport& view) static { return values::check(view.ConstructionPlane().m_plane); });
    case rhino_gumball_basis_view:
        return values::present(viewport, values::Rhino_error::missing).and_then([](const CRhinoViewport& view) static {
            return values::filled(ON_Plane{}, values::Rhino_error::declined, [&](ON_Plane& plane) { return view.VP().GetCameraFrame(plane); });
        });
    }
    return std::unexpected{values::Rhino_error::invalid};
}

auto frame_for(
    const rhino_gumball_placement& placement, std::optional<const CRhinoViewport&> viewport, std::span<const CRhinoObjRef> subjects, std::optional<const CRhinoObjRef&> reference, double tolerance)
    -> std::expected<rhino_gumball_placed_frame, values::Rhino_error> {
    CRhinoGumballFrame frame;
    const bool from_geometry = placement.plane == nullptr && placement.basis == rhino_gumball_basis_geometry && reference
                               && std::apply([&](auto... methods) { return (... || initialize(frame, *reference, tolerance, methods.first)); }, geometry_frames);
    const auto basis = placement.plane != nullptr ? values::plane_of(*placement.plane) : from_geometry ? values::check(frame.m_plane) : plane_in(placement.basis, viewport, reference);
    const auto fixed = values::decode_optional(values::borrowed(placement.pivot), values::point_of);
    return values::build_from(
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
                return values::require((from_geometry || frame.SetFromPlane(plane)) && frame.SetCenter(origin), values::Rhino_error::declined)
                    .and_then([&] { return size_frame(frame, subjects, tolerance, local, derived); })
                    .transform([&] {
                        const auto overrides = vector_of(placement.scale_distance);
                        std::ranges::for_each(std::views::indices(axes), [&](int axis) {
                            frame.m_scale_grip_distance[axis] = (placement.scale_axes & (1U << static_cast<unsigned>(axis))) != 0U ? overrides[axis] : frame.m_scale_grip_distance[axis];
                        });
                        frame.m_scale_mode = placement.scale_mode == nullptr ? frame.m_scale_mode : *placement.scale_mode;
                        return rhino_gumball_placed_frame{.frame = encode(frame), .local_bounds = std::bit_cast<rhino_bounding_box>(local)};
                    });
            });
        },
        basis,
        fixed);
}

}

auto encode(const CRhinoGumballFrame& frame) -> rhino_gumball_frame {
    return rhino_gumball_frame{
        .plane = values::plane_record(frame.m_plane),
        .scale_grip_distance = std::bit_cast<rhino_vector>(frame.m_scale_grip_distance),
        .scale_mode = frame.m_scale_mode,
        .reserved = frame.m_iExtendAxis >= 0 && frame.m_iExtendAxis < axes ? static_cast<std::uint32_t>(frame.m_iExtendAxis + 1) : 0U
    };
}

auto realigned(CRhinoGumballFrame frame, std::span<const CRhinoObjRef> subjects, const CRhinoViewport& viewport, std::optional<ON_Plane> basis, std::uint32_t scale_axes)
    -> std::expected<CRhinoGumballFrame, values::Rhino_error> {
    auto plane = basis ? *basis : subjects.size() == 1U ? subject_basis(subjects.front()) : ON_Plane::World_xy;
    plane.SetOrigin(frame.Center());
    ON_Xform rotation;
    rotation.Rotation(frame.m_plane, plane);
    const auto distances = frame.m_scale_grip_distance;
    return values::require(plane.IsValid() && frame.Transform(rotation), values::Rhino_error::declined)
        .and_then([&] {
            frame.m_scale_grip_distance = distances;
            return scale_axes == 0U || subjects.empty() ? values::all() : values::document_of(viewport.DocumentRuntimeSerialNumber()).and_then([&](const CRhinoDoc& document) {
                return space_of(document, viewport, subjects).and_then([&](ON::active_space space) {
                    return box_in(subjects, frame.m_plane).and_then([&](const ON_BoundingBox& bounds) { return size_frame(frame, subjects, tolerance_in(document, space), bounds, scale_axes); });
                });
            });
        })
        .transform([&] { return std::move(frame); });
}

extern "C" rhino_status rhino_gumball_frame_read(uint32_t document, const rhino_uuid* _Nullable objects, size_t object_count, const rhino_plane* _Nullable plane, rhino_gumball_frame* frame) noexcept {
    return values::boundary(values::borrowed(frame), [document, objects, object_count, plane] {
        return values::require_main_thread().and_then([&] { return values::document_of(document); }).and_then([&](const CRhinoDoc& held) {
            return values::elements_of(objects, object_count)
                .and_then([&](std::span<const rhino_uuid> ids) { return subjects_of(document, whole_objects(document, ids)); })
                .and_then([&](const std::vector<CRhinoObjRef>& subjects) {
                    const auto* const object = subjects.size() == 1U ? subjects.front().Object() : nullptr;
                    rhino_gumball_placement placement{};
                    placement.plane = plane;
                    placement.basis = plane == nullptr && CRhinoMorphControl::Cast(object) != nullptr ? rhino_gumball_basis_geometry : rhino_gumball_basis_object;
                    return values::require(plane != nullptr || !subjects.empty(), values::Rhino_error::invalid)
                        .and_then([&] { return viewport_for(held, {}); })
                        .and_then([&](std::optional<const CRhinoViewport&> viewport) {
                            return space_of(held, viewport, subjects).and_then([&](ON::active_space space) {
                                return frame_for(placement, viewport, subjects, subjects.size() == 1U ? std::optional<const CRhinoObjRef&>{subjects.front()} : std::nullopt, tolerance_in(held, space));
                            });
                        })
                        .transform([](const rhino_gumball_placed_frame& placed) static { return placed.frame; });
                });
        });
    });
}

extern "C" rhino_status rhino_gumball_placement_read(const rhino_gumball_placement* placement, rhino_rows frames) noexcept {
    return values::boundary(
        [frames](const rhino_gumball_placement& requested) {
            const auto laid_out = [&](const CRhinoDoc& document, std::optional<const CRhinoViewport&> viewport, std::span<const CRhinoObjRef> subjects) {
                return space_of(document, viewport, subjects).and_then([&](ON::active_space space) {
                    const auto tolerance = tolerance_in(document, space);
                    const auto reference = requested.reference_index != nullptr ? std::optional<const CRhinoObjRef&>{subjects[*requested.reference_index]} : std::nullopt;
                    const auto resolve = [&](std::span<const CRhinoObjRef> group) {
                        return frame_for(requested, viewport, group, reference ? reference : group.size() == 1U ? std::optional<const CRhinoObjRef&>{group.front()} : std::nullopt, tolerance);
                    };
                    return requested.individual ? values::traverse(subjects, [&](const CRhinoObjRef& subject) { return resolve(std::span{&subject, 1U}); })
                                                      .transform([&](const std::vector<rhino_gumball_placed_frame>& rows) { values::deliver(frames, rows); })
                                                : resolve(subjects).transform([&](const rhino_gumball_placed_frame& row) { values::deliver(frames, std::span{&row, 1U}); });
                });
            };
            return values::require_main_thread().and_then([&] { return values::document_of(requested.document); }).and_then([&](const CRhinoDoc& document) {
                return values::require(values::receiver_of(frames).has_value() && requested.scale_axes <= all_axes && vector_of(requested.scale_distance).IsValid()
                                           && (requested.scale_mode == nullptr || (*requested.scale_mode >= 0 && *requested.scale_mode <= axes + 1))
                                           && (requested.reference_index == nullptr || *requested.reference_index < requested.subject_count),
                    values::Rhino_error::invalid)
                    .and_then([&] { return values::require(requested.subject_count != 0U || requested.individual || requested.plane != nullptr, values::Rhino_error::missing); })
                    .and_then([&] { return values::enumerator_of(requested.basis); })
                    .and_then([&](rhino_gumball_basis) {
                        return values::build_from(std::bind_front(laid_out, std::cref(document)),
                            viewport_for(document, requested.viewport),
                            values::elements_of(requested.subjects, requested.subject_count).and_then([&](std::span<const rhino_gumball_subject> targets) {
                                return subjects_of(requested.document, targets);
                            }));
                    });
            });
        },
        values::borrowed(placement));
}

extern "C" rhino_status rhino_gumball_frame_xform(const rhino_gumball_frame* from, const rhino_gumball_frame* to, rhino_gumball_scale_mode mode, rhino_xform* transform) noexcept {
    return values::boundary(
        values::borrowed(transform),
        [mode](const rhino_gumball_frame& first, const rhino_gumball_frame& last) {
            return values::require(mode >= 0 && mode <= axes + 1, values::Rhino_error::invalid).and_then([&] {
                return values::build_from(
                    [mode](const CRhinoGumballFrame& base, const CRhinoGumballFrame& accepted) {
                        return values::filled(ON_Xform{}, values::Rhino_error::declined, [&](ON_Xform& xform) {
                            return CRhinoGumballFrame::GetXform(base, accepted, mode, xform) && xform.IsValid();
                        }).transform([](const ON_Xform& xform) static { return std::bit_cast<rhino_xform>(xform); });
                    },
                    frame_of(first),
                    frame_of(last));
            });
        },
        values::borrowed(from),
        values::borrowed(to));
}

// --- [DRAGS]

namespace {

auto directions_of(const rhino_gumball& requested) -> std::expected<std::optional<rhino_gumball_directions>, values::Rhino_error> {
    return values::elements_of(requested.directions, requested.direction_count).and_then([&](std::span<const rhino_vector> directions) {
        const auto* const uvn = requested.scope == nullptr ? nullptr : requested.scope->uvn;
        return values::require(directions.empty() || (uvn == nullptr && directions.size() >= compass), values::Rhino_error::invalid).transform([&] {
            return uvn != nullptr       ? std::optional{*uvn}
                   : directions.empty() ? std::nullopt
                                        : std::optional{rhino_gumball_directions{
                                              .east = directions[0],
                                              .west = directions[1],
                                              .north = directions[2],
                                              .south = directions[3],
                                              .normal = directions[4],
                                              .edges = directions.subspan(compass).data(),
                                              .edge_count = directions.size() - compass,
                                              .active_edge = -1,
                                              .reserved = 0U
                                          }};
        });
    });
}

auto set_directions(CRhinoGumballFrame& frame, const rhino_gumball_directions& directions) -> std::expected<void, values::Rhino_error> {
    return values::require(directions.active_edge == -1 || (directions.active_edge >= 0 && std::cmp_less(directions.active_edge, directions.edge_count)), values::Rhino_error::invalid)
        .and_then([&] { return values::elements_of(directions.edges, directions.edge_count); })
        .and_then([](std::span<const rhino_vector> edges) static { return values::simple_array_of(edges, vector_of); })
        .and_then([&](const ON_SimpleArray<ON_3dVector>& edges) {
            const bool compass_set =
                frame.SetUvnDirections(vector_of(directions.east), vector_of(directions.west), vector_of(directions.north), vector_of(directions.south), vector_of(directions.normal));
            const bool extraordinary = frame.SetUvnExtraordinaryDirections(edges);
            return values::require((compass_set || extraordinary) && (extraordinary == (edges.Count() > 0)), values::Rhino_error::invalid);
        })
        .transform([&] { frame.SetActiveUvnExtraordinaryDirection(directions.active_edge); });
}

auto appearance_of(const rhino_gumball_appearance& requested, bool uvn, bool menu) -> std::expected<CRhinoGumballAppearance, values::Rhino_error> {
    return values::require(std::popcount(requested.extend_axes) <= 1 && std::bit_width(requested.cut_axes | requested.extend_axes) <= axes, values::Rhino_error::invalid)
        .and_then([&requested] { return values::flag_set_of(requested.controls); })
        .transform([&](rhino_gumball_control_flags stated) {
            const std::uint32_t shown = std::to_underlying(stated) & (uvn ? uvn_controls : ~0U);
            CRhinoGumballAppearance appearance;
            std::ranges::for_each(controls, [&](const auto& row) { appearance.*row.decoded = (shown & std::to_underlying(row.encoded)) != 0U; });
            appearance.m_bEnableMenu = appearance.m_bEnableMenu && menu;
            appearance.m_iCutAxis = static_cast<std::int8_t>(uvn ? 0U : requested.cut_axes);
            appearance.m_iExtendAxis = uvn || requested.extend_axes == 0U ? -1 : static_cast<std::int8_t>(std::countr_zero(requested.extend_axes));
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

auto options_of(const rhino_gumball& requested, bool uvn) -> std::expected<Drag_options, values::Rhino_error> {
    const auto options =
        [&](rhino_gumball_menu_flags menu, rhino_gumball_drag_kind kind, rhino_gumball_object_snap snap, rhino_gumball_drag_style style, std::optional<ON_Xform> before, ON_wString prompt) {
            const std::array increments{requested.move_step, requested.turn_step, requested.scale_step};
            const bool custom = std::ranges::any_of(increments, [](double step) static { return step > 0.0; }) || uvn || menu != rhino_gumball_menu_flags_none || snap != rhino_gumball_object_snap_host
                                || style != rhino_gumball_drag_style_host || requested.prefer_geometry;
            const Steps steps{
                .move = requested.move_step, .turn = requested.turn_step, .scale = requested.scale_step, .object_snap = snap, .style = style, .menu = menu, .prefer_geometry = requested.prefer_geometry
            };
            return values::require(std::ranges::all_of(increments, [](double step) static { return ON_IsValid(step) && step >= 0.0; }), values::Rhino_error::out_of_range)
                .and_then([&] { return values::require(kind != rhino_gumball_drag_kind_whole || !custom, values::Rhino_error::invalid); })
                .transform([&] {
                    return Drag_options{
                        .steps = kind == rhino_gumball_drag_kind_stepped ? std::optional{steps} : std::nullopt, .pre_transform = before, .prompt = std::move(prompt), .preview = requested.preview
                    };
                });
        };
    return values::build_from(options,
        values::flag_set_of(requested.menu),
        values::enumerator_of(requested.kind),
        values::enumerator_of(requested.object_snap),
        values::enumerator_of(requested.style),
        values::decode_optional(values::borrowed(requested.pre_transform), [](const rhino_xform& raw) { return values::check(std::bit_cast<ON_Xform>(raw)); }),
        values::terminated_text(requested.prompt));
}

}

extern "C" rhino_status rhino_gumball_drag_run(const rhino_gumball* gumball, rhino_gumball_drag* drag, rhino_rows command_text) noexcept {
    return values::boundary(
        values::borrowed(drag),
        [command_text](const rhino_gumball& requested) {
            return values::require_main_thread().and_then([&] { return values::document_of(requested.document); }).and_then([&](CRhinoDoc& document) {
                const auto* const scope = requested.scope;
                const auto subjects = [&] {
                    return scope != nullptr && (scope->subjects != nullptr || scope->subject_count != 0U)
                               ? values::elements_of(scope->subjects, scope->subject_count).and_then([&](std::span<const rhino_gumball_subject> targets) {
                                     return subjects_of(requested.document, targets);
                                 })
                               : values::elements_of(requested.objects, requested.object_count).and_then([&](std::span<const rhino_uuid> ids) {
                                     return subjects_of(requested.document, whole_objects(requested.document, ids));
                                 });
                };
                const auto port = scope == nullptr ? rhino_uuid{} : scope->viewport;
                return directions_of(requested).and_then([&](const std::optional<rhino_gumball_directions>& directions) {
                    const auto directed_frame = [&] {
                        return frame_of(requested.frame).and_then([&](CRhinoGumballFrame frame) {
                            const auto directed = directions ? set_directions(frame, *directions) : values::all();
                            return directed.transform([&] { return std::move(frame); });
                        });
                    };
                    const auto run =
                        [&](CRhinoGumballAppearance appearance, Drag_options options, CRhinoGumballFrame frame, std::vector<CRhinoObjRef> objects, std::optional<const CRhinoViewport&> viewport) {
                            const auto derived = scope == nullptr ? (frame.m_scale_grip_distance.IsZero() ? all_axes : 0U) : scope->scale_axes;
                            return values::require(derived <= all_axes, values::Rhino_error::invalid)
                                .and_then([&] { return values::require(!document.IsHeadless(), values::Rhino_error::unsupported); })
                                .and_then([&] { return space_of(document, viewport, objects); })
                                .and_then([&](ON::active_space space) {
                                    const auto sized = derived == 0U || objects.empty() || (scope != nullptr && !scope->measure_scale)
                                                           ? values::all()
                                                           : box_in(objects, frame.m_plane).and_then([&](const ON_BoundingBox& bounds) {
                                                                 return size_frame(frame, objects, tolerance_in(document, space), bounds, derived);
                                                             });
                                    return sized.and_then([&] {
                                        CRhinoGumball base{space};
                                        frame.m_iExtendAxis = directions ? static_cast<signed char>(-1) : frame.m_iExtendAxis >= 0 ? frame.m_iExtendAxis : appearance.m_iExtendAxis;
                                        base.m_frame = std::move(frame);
                                        base.m_appearance = std::move(appearance);
                                        const bool restricted = space == ON::active_space::page_space || std::ranges::any_of(objects, [](const CRhinoObjRef& subject) static {
                                            return values::borrowed(subject.Object())
                                                .transform([](const CRhinoObject& object) static { return !ON_UuidIsNil(object.Attributes().m_viewport_id); })
                                                .value_or(false);
                                        });
                                        options.viewport = (restricted || !ON_UuidIsNil(std::bit_cast<ON_UUID>(port))) && viewport ? &*viewport : nullptr;
                                        options.scale_axes = derived;
                                        options.geometry_actions = scope != nullptr && scope->geometry_actions;
                                        return options.run(document, base, std::move(objects), command_text);
                                    });
                                });
                        };
                    return values::build_from(run,
                        appearance_of(requested.appearance, directions.has_value(), requested.menu != rhino_gumball_menu_flags_none),
                        options_of(requested, directions.has_value()),
                        directed_frame(),
                        subjects(),
                        viewport_for(document, port));
                });
            });
        },
        values::borrowed(gumball));
}

}
