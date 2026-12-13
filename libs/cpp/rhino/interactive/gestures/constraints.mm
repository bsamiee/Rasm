#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/status.hpp"
#include "rhino/interactive/gestures/drags.hpp"
#include "rhino/interactive/input.h"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/model.hpp"

namespace rasm::rhino::input {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Open {};

struct Normal {
    ON_3dVector vector;
};

struct Direction {
    ON_3dVector vector;
};

struct Freedom final : std::variant<Open, Normal, Direction> {
    using variant::variant;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TRANSFORMING]

auto points_of(const scene::Reader& reader, rasm_rhino_range places, const ON_Xform& outer) -> std::vector<ON_3dPoint> {
    return places_of(reader, places) | std::views::transform([&outer](const ON_3dPoint& point) { return outer * point; }) | std::ranges::to<std::vector>();
}

auto transform_constraint(Constraint constraint, const ON_Xform& outer) -> std::expected<Constraint, Refusal> {
    return outer.IsIdentity() ? std::expected<Constraint, Refusal>{std::move(constraint)}
                              : std::move(constraint)
                                    .visit<std::expected<Constraint, Refusal>>(Overloaded{
                                        [&outer]<typename Shape>(Shape shape) -> std::expected<Constraint, Refusal> {
                                            return shape.Transform(outer) ? std::expected<Constraint, Refusal>{std::move(shape)} : std::unexpected{Refusal::invalid};
                                        },
                                        [](std::monostate held) { return Constraint{held}; },
                                        [&outer](ON_Cylinder cylinder) -> std::expected<Constraint, Refusal> {
                                            const double stretch = (outer * cylinder.circle.plane.zaxis).Length();
                                            cylinder.height[0] *= stretch;
                                            cylinder.height[1] *= stretch;
                                            return cylinder.circle.Transform(outer) ? std::expected<Constraint, Refusal>{cylinder} : std::unexpected{Refusal::invalid};
                                        },
                                        [&outer](const Geometric& geometric) {
                                            std::unique_ptr<ON_Geometry> duplicate{geometric.geometry().Duplicate()};
                                            return require(duplicate && duplicate->Transform(outer), Refusal::invalid).transform([&] {
                                                return Constraint{Geometric{
                                                    .shape = std::shared_ptr<const ON_Geometry>{std::move(duplicate)},
                                                    .offset = geometric.offset,
                                                    .wire_density = geometric.wire_density,
                                                    .face = geometric.face,
                                                }};
                                            });
                                        },
                                        [](Construction_plane held) { return Constraint{held}; },
                                        [](Target_plane held) { return Constraint{held}; },
                                        [&outer](Virtual_plane held) -> std::expected<Constraint, Refusal> {
                                            return held.plane.Transform(outer) ? std::expected<Constraint, Refusal>{held} : std::unexpected{Refusal::invalid};
                                        },
                                    });
}

}

// --- [SHAPES]

namespace {

auto frame_axes(const ON_Plane& plane, std::uint32_t axes) -> Frame {
    Frame frame{.plane = plane, .directions = {plane.xaxis, plane.yaxis, plane.zaxis}, .slots = {}, .count = static_cast<std::size_t>(std::popcount(axes))};
    std::ranges::copy(std::views::indices(scene::coordinates) | std::views::filter([axes](std::size_t axis) { return (axes & (1U << axis)) != 0U; }), frame.slots.begin());
    return frame;
}

auto defining_frame(const scene::Reader& reader, const rasm_rhino_motion& motion) -> Frame {
    const auto plane = [&] { return scene::plane_at([&](std::size_t index) { return reader.list().values[motion.components.first + index].current; }); };
    return frame_axes(scene::moves_plane(motion) ? plane() : frame_at(reader, motion.plane, motion.origin), motion.axes);
}

}

auto frame_of(const scene::Reader& reader, const rasm_rhino_motion& motion) -> std::optional<Frame> {
    return scene::moves_plane(motion) ? std::nullopt : std::optional{defining_frame(reader, motion)};
}

auto rail_of(const scene::Reader& reader, const rasm_rhino_rail& rail) -> std::shared_ptr<const ON_Curve> {
    return rail.places.count != 0U ? std::shared_ptr<const ON_Curve>{curve_of(reader, rail.places, rail.degree, rasm_rhino_path_flags{})}
                                   : reader.rows().geometries[rail.geometry].visit(Overloaded{
                                         [](const std::shared_ptr<const ON_Curve>& curve) { return curve; },
                                         [](const auto&) -> std::shared_ptr<const ON_Curve> { __builtin_verbose_trap("rasm-rhino", "rail geometry decoded as a curve holds another class"); },
                                     });
}

namespace {

auto freedom_of(const scene::Reader& reader, const rasm_rhino_motion& motion, const Rail_path& rail, const ON_3dPoint& handle) -> Freedom {
    const Frame frame = defining_frame(reader, motion);
    const std::span<const std::size_t> axes = frame.axes();
    const ON_3dPoint& origin = frame.plane.origin;
    const auto spanned = [&] {
        return axes.size() == 1U   ? Freedom{Direction{frame.directions[axes[0]]}}
               : axes.size() == 2U ? Freedom{Normal{ON_CrossProduct(frame.directions[axes[0]], frame.directions[axes[1]])}}
                                   : Freedom{Open{}};
    };
    switch (motion.kind) {
    case rasm_rhino_motion_kind_translate:
        return spanned();
    case rasm_rhino_motion_kind_rotate:
        return axes.size() == 1U ? Freedom{Normal{frame.directions[axes[0]]}} : Freedom{Open{}};
    case rasm_rhino_motion_kind_scale:
        return motion.components.count != 1U || axes.size() <= 1U ? spanned() : handle.DistanceTo(origin) <= ON_ZERO_TOLERANCE ? Freedom{Open{}} : Freedom{Direction{handle - origin}};
    case rasm_rhino_motion_kind_along: {
        ON_Plane flat;
        return rail.curve && rail.curve->IsPlanar(&flat) ? Freedom{Normal{flat.zaxis}} : Freedom{Open{}};
    }
    }
    unreachable_enumerator();
}

auto motion_constraint_of(const scene::Reader& reader, const rasm_rhino_motion& motion, const Rail_path& rail, const ON_3dPoint& handle) -> Constraint {
    const Frame frame = defining_frame(reader, motion);
    const std::span<const std::size_t> axes = frame.axes();
    const ON_3dPoint& origin = frame.plane.origin;
    const auto spanned = [&](const ON_3dPoint& point) {
        return axes.size() == 1U   ? Constraint{ON_Line{point, point + frame.directions[axes[0]]}}
               : axes.size() == 2U ? Constraint{ON_Plane{point, frame.directions[axes[0]], frame.directions[axes[1]]}}
                                   : Constraint{std::monostate{}};
    };
    switch (motion.kind) {
    case rasm_rhino_motion_kind_translate:
        return spanned(handle);
    case rasm_rhino_motion_kind_rotate: {
        const auto circle = [&] {
            const ON_3dVector& axis = frame.directions[axes[0]];
            const ON_3dPoint center = ON_Line{origin, origin + axis}.ClosestPointTo(handle);
            const double radius = center.DistanceTo(handle);
            return radius > ON_ZERO_TOLERANCE ? Constraint{ON_Circle{ON_Plane{center, axis}, radius}} : Constraint{ON_Plane{origin, axis}};
        };
        return axes.size() == 1U ? circle() : Constraint{};
    }
    case rasm_rhino_motion_kind_scale:
        return motion.components.count == 1U && axes.size() > 1U ? (handle.DistanceTo(origin) > ON_ZERO_TOLERANCE ? Constraint{ON_Line{origin, handle}} : Constraint{std::monostate{}})
                                                                 : spanned(origin);
    case rasm_rhino_motion_kind_along: {
        return rail.curve ? Constraint{Geometric{.shape = std::shared_ptr<const ON_Geometry>{rail.curve}}} : Constraint{std::monostate{}};
    }
    }
    unreachable_enumerator();
}

auto shape_of(const scene::Reader& reader, std::span<const rasm_rhino_motion> motions, std::span<const Rail_path> rails, const ON_3dPoint& handle) -> Constraint {
    const auto freedom = [&](const rasm_rhino_motion& motion, const Rail_path& rail) { return freedom_of(reader, motion, rail, handle); };
    const auto joined = [](const Freedom& left, const Freedom& right) {
        return std::visit(Overloaded{
                              [](const Direction& first, const Direction& second) {
                                  return first.vector.IsParallelTo(second.vector) != 0 ? Freedom{first} : Freedom{Normal{ON_CrossProduct(first.vector, second.vector)}};
                              },
                              [](const Normal& plane, const Direction& line) { return line.vector.IsPerpendicularTo(plane.vector) ? Freedom{plane} : Freedom{Open{}}; },
                              [](const Direction& line, const Normal& plane) { return line.vector.IsPerpendicularTo(plane.vector) ? Freedom{plane} : Freedom{Open{}}; },
                              [](const Normal& first, const Normal& second) { return first.vector.IsParallelTo(second.vector) != 0 ? Freedom{first} : Freedom{Open{}}; },
                              [](const auto&, const auto&) { return Freedom{Open{}}; },
                          },
            left,
            right);
    };
    const auto shared = [&] { return std::ranges::fold_left(std::views::zip_transform(freedom, motions.subspan(1U), rails.subspan(1U)), freedom(motions.front(), rails.front()), joined); };
    return motions.empty()        ? Constraint{}
           : motions.size() == 1U ? motion_constraint_of(reader, motions.front(), rails.front(), handle)
                                  : shared().visit(Overloaded{
                                        [](Open) { return Constraint{std::monostate{}}; },
                                        [&handle](const Normal& normal) { return Constraint{ON_Plane{handle, normal.vector}}; },
                                        [&handle](const Direction& direction) { return Constraint{ON_Line{handle, handle + direction.vector}}; },
                                    });
}

auto constraint_of(const rasm_rhino_constraint& stated, std::invocable auto geometry) -> std::expected<Constraint, Refusal> {
    const rasm_rhino_constraint_data& data = stated.data;
    const auto shaped = [](auto shape) { return Constraint{std::move(shape)}; };
    switch (stated.kind) {
    case rasm_rhino_constraint_kind_none:
        return Constraint{};
    case rasm_rhino_constraint_kind_line:
        return line_of(data.line).transform(shaped);
    case rasm_rhino_constraint_kind_arc:
        return arc_of(data.arc).transform(shaped);
    case rasm_rhino_constraint_kind_circle:
        return circle_of(data.circle).transform(shaped);
    case rasm_rhino_constraint_kind_plane:
        return plane_of(data.plane).transform(shaped);
    case rasm_rhino_constraint_kind_sphere:
        return sphere_of(data.sphere).transform(shaped);
    case rasm_rhino_constraint_kind_cylinder:
        return cylinder_of(data.cylinder).transform(shaped);
    case rasm_rhino_constraint_kind_geometry:
        return build_from([&stated](auto shape, double offset) { return Constraint{Geometric{.shape = std::move(shape), .offset = offset, .wire_density = stated.wire_density, .face = stated.face}}; },
            std::invoke(geometry),
            valid(stated.offset));
    case rasm_rhino_constraint_kind_construction_plane:
        return Construction_plane{};
    case rasm_rhino_constraint_kind_target_plane:
        return Target_plane{};
    case rasm_rhino_constraint_kind_virtual_plane:
        return plane_of(data.plane).transform([](const ON_Plane& plane) { return Constraint{Virtual_plane{.plane = plane}}; });
    }
    return std::unexpected{Refusal::invalid};
}

auto reference_of(const rasm_rhino_point_reference& reference) -> std::expected<std::optional<CRhinoObjRef>, Refusal> {
    return reference.target.document == CRhinoDoc::NullRuntimeSerialNumber
               ? std::expected<std::optional<CRhinoObjRef>, Refusal>{std::nullopt}
               : object_of(reference.target).transform([&reference](const CRhinoObject& object) {
                     CRhinoObjRef held{&object};
                     held.SetSelectionComponent(ON_COMPONENT_INDEX{ON_COMPONENT_INDEX::Type(reference.component_kind), reference.component_index});
                     return std::optional{std::move(held)};
                 });
}

auto bounds_of(bool stated, const rasm_rhino_bounding_box& bounds) -> std::expected<std::optional<ON_BoundingBox>, Refusal> {
    return decode_optional(stated ? std::optional<const rasm_rhino_bounding_box&>{bounds} : std::nullopt, [](const rasm_rhino_bounding_box& box) { return check(std::bit_cast<ON_BoundingBox>(box)); });
}

auto apply_constraint(const Settings& settings, CRhinoGetPoint& getter) -> std::expected<void, Refusal> {
    const auto flag = [mask = settings.flags](rasm_rhino_drag_flags bit) { return magic_enum::enum_flags_test(mask, bit); };
    const auto off = flag(rasm_rhino_drag_flags_off_object);
    return settings.constraint.visit<std::expected<void, Refusal>>(Overloaded{
        [](std::monostate) { return std::expected<void, Refusal>{}; },
        [&getter]<typename Shape>(const Shape& shape) { return require(getter.Constrain(shape), Refusal::declined); },
        [&getter, &settings](const ON_Plane& plane) { return require(getter.Constrain(plane, settings.elevator != 0), Refusal::declined); },
        [&](const Geometric& geometric) {
            const ON_Geometry& geometry = geometric.geometry();
            const bool offset = std::fabs(geometric.offset) > 0.0;
            const bool has_face = geometric.face >= 0;
            const bool has_isocurves = geometric.wire_density >= 0;
            const auto plain = [&](const auto& held) {
                return require(!offset && !has_face && !has_isocurves, Refusal::unsupported).and_then([&] { return require(getter.Constrain(held, off), Refusal::declined); });
            };
            const auto with_offset = [&](const auto& held) {
                return require(!has_face && !has_isocurves, Refusal::unsupported).and_then([&] {
                    return require(offset ? getter.ConstrainEx(held, off, geometric.offset) : getter.Constrain(held, off), Refusal::declined);
                });
            };
            const auto face = [&](const ON_BrepFace& held) {
                return require(!offset && !has_face, Refusal::unsupported).and_then([&] { return require(getter.Constrain(held, geometric.wire_density, off), Refusal::declined); });
            };
            const auto brep = [&](const ON_Brep& held) {
                return require(!offset, Refusal::unsupported).and_then([&] { return require(getter.Constrain(held, geometric.wire_density, geometric.face, off), Refusal::declined); });
            };
            return borrowed(ON_Curve::Cast(&geometry))
                .transform(plain)
                .or_else([&] { return borrowed(ON_BrepFace::Cast(&geometry)).transform(face); })
                .or_else([&] { return borrowed(ON_Surface::Cast(&geometry)).transform(plain); })
                .or_else([&] { return borrowed(ON_Brep::Cast(&geometry)).transform(brep); })
                .or_else([&] { return borrowed(ON_Mesh::Cast(&geometry)).transform(with_offset); })
                .or_else([&] { return borrowed(ON_SubD::Cast(&geometry)).transform(with_offset); })
                .value_or(std::unexpected{Refusal::mismatched});
        },
        [&](Construction_plane) { return require(getter.ConstrainToConstructionPlane(flag(rasm_rhino_drag_flags_through_base), flag(rasm_rhino_drag_flags_projects_snaps)), Refusal::declined); },
        [&getter](Target_plane) { return require(getter.ConstrainToTargetPlane(), Refusal::declined); },
        [&getter](const Virtual_plane& plane) { return require(getter.ConstrainToVirtualCPlaneIntersection(plane.plane), Refusal::declined); },
    });
}

}

// --- [CONSTRAINTS]

auto settings_of(const scene::Reader& reader, std::span<const Rail_path> rails, const ON_Xform& outer, const ON_Xform& motions, const ON_3dPoint& start, std::uint32_t document)
    -> std::expected<Settings, Refusal> {
    const scene::Rows& rows = reader.rows();
    return scene::drag_of(rows, reader.part())
        .transform([&](const rasm_rhino_drag& drag) {
            return build_from(
                [&](Constraint constraint, std::optional<CRhinoObjRef> base_object) {
                    const std::vector<ON_3dPoint> base = points_of(reader, drag.base, outer);
                    return Settings{
                        .constraint = std::move(constraint),
                        .base = base.empty() ? std::nullopt : std::optional{base.front()},
                        .base_object = std::move(base_object),
                        .distance = drag.distance.count == 0U ? std::nullopt : std::optional{evaluate(reader, rows.scalars[drag.distance.first])},
                        .excluded =
                            drag.excluded.document == CRhinoDoc::NullRuntimeSerialNumber ? std::nullopt : std::optional{CRhinoObjRef{drag.excluded.document, std::bit_cast<ON_UUID>(drag.excluded.id)}},
                        .draw_bounds =
                            bounds_of(magic_enum::enum_flags_test(drag.flags, rasm_rhino_drag_flags_draw_bounds), drag.draw_bounds).value_or(std::nullopt).transform([&](ON_BoundingBox bounds) {
                                bounds.Transform(outer);
                                return bounds;
                            }),
                        .snap_points = points_of(reader, drag.snap_points, outer),
                        .construction_points = points_of(reader, drag.construction_points, outer),
                        .previews = scene::slice(rows.objects, drag.previews)
                                    | std::views::transform([document](const ON_UUID& id) { return borrowed(CRhinoObject::FromId(document, id)); })
                                    | std::views::join
                                    | std::views::transform([](const CRhinoObject& object) { return CRhinoObjRef{&object}; })
                                    | std::ranges::to<std::vector>(),
                        .flags = drag.flags,
                        .elevator = drag.elevator,
                    };
                },
                drag.constraint.kind == rasm_rhino_constraint_kind_none
                    ? transform_constraint(shape_of(reader, scene::slice(rows.motions, drag.motions), rails, motions.Inverse() * start), motions)
                    : constraint_of(drag.constraint,
                          [&] {
                              return std::expected<std::shared_ptr<const ON_Geometry>, Refusal>{
                                  rows.geometries[drag.constraint.data.geometry].visit<std::shared_ptr<const ON_Geometry>>([](const auto& geometry) { return geometry; })};
                          })
                          .and_then([&outer](Constraint constraint) { return transform_constraint(std::move(constraint), outer); }),
                reference_of(drag.base_object));
        })
        .value_or(Settings{});
}

// --- [GETTERS]

Snap_exclusions::Snap_exclusions(const Settings& settings) {
    const auto exclude = [&](const CRhinoObjRef& object) {
        const ON_UUID id = object.ObjectUuid();
        id == ON_nil_uuid ? static_cast<void>(0) : static_cast<void>(objects_[object.DocumentRuntimeSerialNumber()].AddUuid(id));
    };
    std::ranges::for_each(settings.excluded, exclude);
    std::ranges::for_each(settings.previews, exclude);
}

auto Snap_exclusions::allows(const CRhinoGetPoint& getter) const -> bool {
    const CRhinoSnapEvent& snap = getter.SnapEvent();
    const auto excludes = [&](const CRhinoObjRef& reference) {
        const auto document = objects_.find(reference.DocumentRuntimeSerialNumber());
        return document != objects_.end() && document->second.FindUuid(reference.ObjectUuid());
    };
    return objects_.empty() || (snap.m_snap_mode == CRhinoAppSettings::os_none && !snap.m_bInferred) || !(excludes(snap.m_objref) || excludes(snap.m_second_objref));
}

namespace {

auto configure_point_aids(const Settings& settings, CRhinoGetPoint& getter) -> void {
    const auto flag = [mask = settings.flags](rasm_rhino_drag_flags bit) { return magic_enum::enum_flags_test(mask, bit); };
    const auto permit = [&flag](rasm_rhino_drag_flags bit) { return static_cast<BOOL32>(flag(bit)); };
    std::ranges::for_each(settings.base_object, [&](const CRhinoObjRef& object) { getter.SetBaseObjRef(object); });
    auto previews = settings.previews | std::views::transform(&CRhinoObjRef::Object) | std::views::filter([](const CRhinoObject* object) { return object != nullptr; });
    const auto primary = settings.excluded.and_then([](const CRhinoObjRef& object) { return borrowed(object.Object()); });
    getter.ProhibitObjectSnap(primary ? &*primary : previews.empty() ? nullptr : *previews.begin());
    std::ranges::for_each(settings.distance, [&](double distance) { getter.ConstrainDistanceFromBasePoint(distance); });
    std::ranges::for_each(settings.draw_bounds, [&](const ON_BoundingBox& bounds) { getter.SetDynamicDrawBounds(bounds); });
    getter.SetDrawsShadedMeshes(flag(rasm_rhino_drag_flags_shaded_meshes));
    getter.AddSnapPoints(static_cast<int>(settings.snap_points.size()), settings.snap_points.data());
    std::ranges::for_each(settings.construction_points, [&](const ON_3dPoint& point) { getter.AddConstructionPoint(point); });
    getter.PermitObjectSnap(permit(rasm_rhino_drag_flags_object_snap));
    getter.PermitOrthoSnap(permit(rasm_rhino_drag_flags_ortho));
    std::ranges::for_each(
        settings.base | std::views::filter([&flag](const ON_3dPoint&) { return flag(rasm_rhino_drag_flags_tracking_line); }), [&](const ON_3dPoint& base) { getter.DrawLineFromPoint(base, TRUE); });
    getter.PermitFromOption(permit(rasm_rhino_drag_flags_from));
    getter.PermitTabMode(flag(rasm_rhino_drag_flags_tab));
    const auto curve_marks = permit(rasm_rhino_drag_flags_curve_marks);
    getter.EnableCurveSnapTangentBar(curve_marks);
    getter.EnableCurveSnapPerpBar(curve_marks);
    getter.EnableCurveSnapArrow(curve_marks);
    getter.PermitElevatorMode(settings.elevator);
}

auto settings_of(const rasm_rhino_point_guide& guide) -> std::expected<Settings, Refusal> {
    return build_from(
        [](Constraint constraint,
            std::optional<CRhinoObjRef> base_object,
            std::optional<CRhinoObjRef> excluded,
            std::optional<ON_BoundingBox> bounds,
            std::optional<ON_3dPoint> base,
            std::optional<double> distance,
            rasm_rhino_drag_flags flags,
            int elevator) {
            return Settings{
                .constraint = std::move(constraint),
                .base = base,
                .base_object = std::move(base_object),
                .distance = distance,
                .excluded = std::move(excluded),
                .draw_bounds = bounds,
                .flags = flags,
                .elevator = elevator,
            };
        },
        constraint_of(guide.constraint, [&] { return geometry_of<ON_Geometry>(guide.geometry); }),
        reference_of(guide.base_object),
        reference_of({.target = guide.excluded, .component_kind = 0, .component_index = -1}),
        bounds_of(magic_enum::enum_flags_test(guide.flags, rasm_rhino_drag_flags_draw_bounds), guide.draw_bounds),
        decode_optional(guide.has_base ? std::optional<const rasm_rhino_point&>{guide.base} : std::nullopt, point_of),
        decode_optional(guide.has_distance ? std::optional<const double&>{guide.distance} : std::nullopt, valid),
        flag_set_of(guide.flags),
        require(guide.elevator >= 0 && guide.elevator <= 2, Refusal::out_of_range).transform([&guide] { return guide.elevator; }));
}

}

Defined_drag::Defined_drag(Subject& subject)
    : subject_{subject} {
    AcceptNumber(true);
    ConstrainDistanceFromBasePoint(0.0);
    configure_point_aids(Settings{}, *this);
    SetCommandPrompt(subject.prompt());
}

auto apply(const Settings& settings, CRhinoGetPoint& getter) -> std::expected<void, Refusal> {
    std::ranges::for_each(settings.base, [&](const ON_3dPoint& base) { getter.SetBasePoint(base, true); });
    return apply_constraint(settings, getter).transform([&] { configure_point_aids(settings, getter); });
}

auto Defined_drag::configure(const Settings& settings) -> std::expected<void, Refusal> {
    return apply(settings, *this).transform([&] {
        exclusions_ = Snap_exclusions{settings};
        std::ranges::for_each(settings.previews | std::views::transform([](const CRhinoObjRef& preview) { return borrowed(preview.Object()); }) | std::views::join,
            [&](const CRhinoObject& object) { AppendObject(&object); });
    });
}

extern "C" rasm_rhino_status rasm_rhino_input_point_guide(void* getter, const rasm_rhino_point_guide* guide) noexcept {
    return boundary(
        [](CRhinoGetPoint& point, const rasm_rhino_point_guide& description) { return settings_of(description).and_then([&point](const Settings& settings) { return apply(settings, point); }); },
        borrowed(static_cast<CRhinoGetPoint*>(getter)),
        borrowed(guide));
}

}
