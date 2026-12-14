#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>
#include <magic_enum/magic_enum_switch.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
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
                                            const ON_3dVector along = outer * cylinder.circle.plane.zaxis;
                                            const double stretch = cylinder.circle.Transform(outer) ? along * cylinder.circle.plane.zaxis : 0.0;
                                            const auto [low, high] = std::ranges::minmax({stretch * cylinder.height[0], stretch * cylinder.height[1]});
                                            cylinder.height[0] = low;
                                            cylinder.height[1] = high;
                                            return std::isnormal(stretch) ? std::expected<Constraint, Refusal>{cylinder} : std::unexpected{Refusal::invalid};
                                        },
                                        [&outer](const Geometric& geometric) {
                                            std::unique_ptr<ON_Geometry> duplicate{geometric.shape->Duplicate()};
                                            return require(duplicate && duplicate->Transform(outer), Refusal::invalid).transform([&] {
                                                return Constraint{Geometric{
                                                    .shape = std::move(duplicate),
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

auto frame_of(const scene::Reader& reader, const rasm_rhino_motion& motion) -> Frame {
    const auto held = [&] { return scene::plane_at([&](std::size_t index) { return reader.list().values[motion.components.first + index].current; }); };
    const ON_Plane plane = scene::moves_plane(motion) ? held() : frame_at(reader, motion.plane, motion.origin);
    Frame frame{.plane = plane, .directions = {plane.xaxis, plane.yaxis, plane.zaxis}, .slots = {}, .count = static_cast<std::size_t>(std::popcount(motion.axes))};
    std::ranges::copy(std::views::indices(frame.slots.size()) | std::views::filter([axes = motion.axes](std::size_t axis) { return (axes & (1U << axis)) != 0U; }), frame.slots.begin());
    return frame;
}

auto rail_of(const scene::Reader& reader, const rasm_rhino_rail& rail) -> std::shared_ptr<const ON_Curve> {
    return rail.places.count != 0U ? std::shared_ptr<const ON_Curve>{curve_of(reader, rail.places, rail.degree, rasm_rhino_path_flags{})}
                                   : reader.rows().geometries[rail.geometry].visit(Overloaded{
                                         [](const std::shared_ptr<const ON_Curve>& curve) { return curve; },
                                         [](const auto&) -> std::shared_ptr<const ON_Curve> { __builtin_verbose_trap("rasm-rhino", "rail geometry decoded as a curve holds another class"); },
                                     });
}

namespace {

auto spanned(const Frame& frame, const ON_3dPoint& point) -> Constraint {
    const std::span<const std::size_t> axes = frame.axes();
    return axes.size() == 1U   ? Constraint{ON_Line{point, point + frame.directions[axes[0]]}}
           : axes.size() == 2U ? Constraint{ON_Plane{point, frame.directions[axes[0]], frame.directions[axes[1]]}}
                               : Constraint{};
}

auto circled(const Frame& frame, const ON_3dPoint& handle) -> Constraint {
    const ON_3dPoint& origin = frame.plane.origin;
    const ON_3dVector& axis = frame.directions[frame.slots[0]];
    const ON_3dPoint center = ON_Line{origin, origin + axis}.ClosestPointTo(handle);
    const double radius = center.DistanceTo(handle);
    return radius > ON_ZERO_TOLERANCE ? Constraint{ON_Circle{ON_Plane{center, axis}, radius}} : Constraint{ON_Plane{origin, axis}};
}

auto constraint_of(const rasm_rhino_motion& motion, const Motion_start& start, const ON_3dPoint& handle) -> Constraint {
    return magic_enum::enum_switch<Constraint>(Overloaded{
                                                   [&](magic_enum::enum_constant<rasm_rhino_motion_kind_translate>) { return spanned(start.frame, handle); },
                                                   [&](magic_enum::enum_constant<rasm_rhino_motion_kind_rotate>) { return start.frame.count == 1U ? circled(start.frame, handle) : Constraint{}; },
                                                   [&](magic_enum::enum_constant<rasm_rhino_motion_kind_scale>) {
                                                       const ON_3dPoint& origin = start.frame.plane.origin;
                                                       return motion.components.count != 1U || start.frame.count <= 1U ? spanned(start.frame, origin)
                                                              : handle.DistanceTo(origin) > ON_ZERO_TOLERANCE          ? Constraint{ON_Line{origin, handle}}
                                                                                                                       : Constraint{};
                                                   },
                                                   [&](magic_enum::enum_constant<rasm_rhino_motion_kind_along>) { return start.rail ? Constraint{Geometric{.shape = start.rail}} : Constraint{}; },
                                               },
        motion.kind,
        Constraint{});
}

auto freedom_of(const Constraint& constraint) -> Freedom {
    return constraint.visit<Freedom>(Overloaded{
        [](const ON_Line& line) { return Direction{line.Direction()}; },
        [](const ON_Plane& plane) { return Normal{plane.zaxis}; },
        [](const ON_Circle& circle) { return Normal{circle.plane.zaxis}; },
        [](const Geometric& geometric) {
            ON_Plane flat;
            return borrowed(ON_Curve::Cast(geometric.shape.get()))
                .transform([&flat](const ON_Curve& curve) { return curve.IsPlanar(&flat) ? Freedom{Normal{flat.zaxis}} : Freedom{}; })
                .value_or(Freedom{});
        },
        [](const auto&) { return Open{}; },
    });
}

auto joined(const Freedom& first, const Freedom& second) -> Freedom {
    return std::visit<Freedom>(
        Overloaded{
            [](const Direction& left, const Direction& right) { return left.vector.IsParallelTo(right.vector) != 0 ? Freedom{left} : Freedom{Normal{ON_CrossProduct(left.vector, right.vector)}}; },
            [](const Normal& plane, const Direction& line) { return line.vector.IsPerpendicularTo(plane.vector) ? Freedom{plane} : Freedom{}; },
            [](const Direction& line, const Normal& plane) { return line.vector.IsPerpendicularTo(plane.vector) ? Freedom{plane} : Freedom{}; },
            [](const Normal& left, const Normal& right) { return left.vector.IsParallelTo(right.vector) != 0 ? Freedom{left} : Freedom{}; },
            [](const auto&, const auto&) { return Open{}; },
        },
        first,
        second);
}

auto shape_of(std::span<const rasm_rhino_motion> motions, std::span<const Motion_start> starts, const ON_3dPoint& handle) -> Constraint {
    const auto constrained = std::views::zip_transform([&handle](const rasm_rhino_motion& motion, const Motion_start& start) { return constraint_of(motion, start, handle); }, motions, starts);
    const auto shared = [&] {
        return std::ranges::fold_left(
            constrained, std::optional<Freedom>{}, [](const std::optional<Freedom>& held, const Constraint& next) { return std::optional{held ? joined(*held, freedom_of(next)) : freedom_of(next)}; })
            .value_or(Freedom{})
            .visit<Constraint>(Overloaded{
                [](Open) { return Constraint{}; },
                [&handle](const Normal& normal) { return ON_Plane{handle, normal.vector}; },
                [&handle](const Direction& direction) { return ON_Line{handle, handle + direction.vector}; },
            });
    };
    return motions.size() == 1U ? Constraint{constrained.front()} : shared();
}

// --- [DECODING]

constexpr auto shaped = [](auto shape) static { return Constraint{std::move(shape)}; };

auto constraint_of(const rasm_rhino_constraint& stated, std::invocable auto geometry) -> std::expected<Constraint, Refusal> {
    return magic_enum::enum_switch<std::expected<Constraint, Refusal>>(
        Overloaded{
            [](magic_enum::enum_constant<rasm_rhino_constraint_kind_none>) { return Constraint{}; },
            [&stated](magic_enum::enum_constant<rasm_rhino_constraint_kind_line>) { return line_of(stated.data.line).transform(shaped); },
            [&stated](magic_enum::enum_constant<rasm_rhino_constraint_kind_arc>) { return arc_of(stated.data.arc).transform(shaped); },
            [&stated](magic_enum::enum_constant<rasm_rhino_constraint_kind_circle>) { return circle_of(stated.data.circle).transform(shaped); },
            [&stated](magic_enum::enum_constant<rasm_rhino_constraint_kind_plane>) { return plane_of(stated.data.plane).transform(shaped); },
            [&stated](magic_enum::enum_constant<rasm_rhino_constraint_kind_sphere>) { return sphere_of(stated.data.sphere).transform(shaped); },
            [&stated](magic_enum::enum_constant<rasm_rhino_constraint_kind_cylinder>) { return cylinder_of(stated.data.cylinder).transform(shaped); },
            [&](magic_enum::enum_constant<rasm_rhino_constraint_kind_geometry>) {
                return build_from([&stated](std::shared_ptr<const ON_Geometry> shape,
                                      double offset) { return Constraint{Geometric{.shape = std::move(shape), .offset = offset, .wire_density = stated.wire_density, .face = stated.face}}; },
                    geometry(),
                    valid(stated.offset));
            },
            [](magic_enum::enum_constant<rasm_rhino_constraint_kind_construction_plane>) { return Constraint{Construction_plane{}}; },
            [](magic_enum::enum_constant<rasm_rhino_constraint_kind_target_plane>) { return Constraint{Target_plane{}}; },
            [&stated](magic_enum::enum_constant<rasm_rhino_constraint_kind_virtual_plane>) {
                return plane_of(stated.data.plane).transform([](const ON_Plane& plane) { return Constraint{Virtual_plane{.plane = plane}}; });
            },
        },
        stated.kind,
        std::unexpected{Refusal::invalid});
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
    const bool off = settings.sets(rasm_rhino_drag_flags_off_object);
    return settings.constraint.visit<std::expected<void, Refusal>>(Overloaded{
        [](std::monostate) { return std::expected<void, Refusal>{}; },
        [&getter]<typename Shape>(const Shape& shape) { return require(getter.Constrain(shape), Refusal::declined); },
        [&getter, &settings](const ON_Plane& plane) { return require(getter.Constrain(plane, settings.elevator != 0), Refusal::declined); },
        [&](const Geometric& geometric) {
            const ON_Geometry& geometry = *geometric.shape;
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
        [&](Construction_plane) {
            return require(getter.ConstrainToConstructionPlane(settings.sets(rasm_rhino_drag_flags_through_base), settings.sets(rasm_rhino_drag_flags_projects_snaps)), Refusal::declined);
        },
        [&getter](Target_plane) { return require(getter.ConstrainToTargetPlane(), Refusal::declined); },
        [&getter](const Virtual_plane& plane) { return require(getter.ConstrainToVirtualCPlaneIntersection(plane.plane), Refusal::declined); },
    });
}

}

// --- [CONSTRAINTS]

auto settings_of(const scene::Reader& reader, std::span<const Motion_start> starts, const ON_Xform& motions, const ON_3dPoint& start, std::uint32_t document) -> std::expected<Settings, Refusal> {
    const scene::Rows& rows = reader.rows();
    const ON_Xform outer = motions * framing_of(reader);
    const auto moved = [&outer](Constraint constraint) { return transform_constraint(std::move(constraint), outer); };
    return scene::drag_of(rows, reader.part())
        .transform([&](const rasm_rhino_drag& drag) {
            return build_from(
                [&](Constraint constraint, std::optional<CRhinoObjRef> base_object, std::optional<ON_BoundingBox> bounds) {
                    auto base = places_of(reader, drag.base) | std::views::transform([&outer](const ON_3dPoint& point) { return outer * point; });
                    return Settings{
                        .constraint = std::move(constraint),
                        .base = base.empty() ? std::nullopt : std::optional{base.front()},
                        .base_object = std::move(base_object),
                        .distance = drag.distance.count == 0U ? std::nullopt : std::optional{evaluate(reader, rows.scalars[drag.distance.first])},
                        .excluded =
                            drag.excluded.document == CRhinoDoc::NullRuntimeSerialNumber ? std::nullopt : std::optional{CRhinoObjRef{drag.excluded.document, std::bit_cast<ON_UUID>(drag.excluded.id)}},
                        .draw_bounds = bounds,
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
                    ? transform_constraint(shape_of(scene::slice(rows.motions, drag.motions), starts, motions.Inverse() * start), motions)
                    : constraint_of(drag.constraint,
                          [&] {
                              return std::expected<std::shared_ptr<const ON_Geometry>, Refusal>{
                                  rows.geometries[drag.constraint.data.geometry].visit<std::shared_ptr<const ON_Geometry>>([](const auto& geometry) { return geometry; })};
                          })
                          .and_then(moved),
                reference_of(drag.base_object),
                bounds_of(magic_enum::enum_flags_test(drag.flags, rasm_rhino_drag_flags_draw_bounds), drag.draw_bounds).and_then([&outer](std::optional<ON_BoundingBox> bounds) {
                    return require(!bounds || bounds->Transform(outer), Refusal::invalid).transform([&bounds] { return bounds; });
                }));
        })
        .value_or(Settings{});
}

// --- [GETTERS]

Snap_exclusions::Snap_exclusions(const Settings& settings) {
    const auto named = std::views::filter([](const CRhinoObjRef& object) { return object.ObjectUuid() != ON_nil_uuid; });
    const auto exclude = [this](const CRhinoObjRef& object) { objects_[object.DocumentRuntimeSerialNumber()].insert(object.ObjectUuid()); };
    std::ranges::for_each(settings.excluded | named, exclude);
    std::ranges::for_each(settings.previews | named, exclude);
}

auto Snap_exclusions::allows(const CRhinoGetPoint& getter) const -> bool {
    const CRhinoSnapEvent& snap = getter.SnapEvent();
    const auto excludes = [&](const CRhinoObjRef& reference) {
        const auto document = objects_.find(reference.DocumentRuntimeSerialNumber());
        return document != objects_.end() && document->second.contains(reference.ObjectUuid());
    };
    return objects_.empty() || (snap.m_snap_mode == CRhinoAppSettings::os_none && !snap.m_bInferred) || !(excludes(snap.m_objref) || excludes(snap.m_second_objref));
}

namespace {

auto previewed(const Settings& settings [[clang::lifetimebound]]) {
    return settings.previews | std::views::transform([](const CRhinoObjRef& preview) { return borrowed(preview.Object()); }) | std::views::join;
}

auto configure_point_aids(const Settings& settings, CRhinoGetPoint& getter) -> void {
    const auto permit = [&settings](rasm_rhino_drag_flags bit) { return static_cast<BOOL32>(settings.sets(bit)); };
    std::ranges::for_each(settings.base_object, [&](const CRhinoObjRef& object) { getter.SetBaseObjRef(object); });
    const auto prohibited = settings.excluded.and_then([](const CRhinoObjRef& object) { return borrowed(object.Object()); }).or_else([&settings] {
        auto previews = previewed(settings);
        const auto first = previews.begin();
        return first == previews.end() ? std::nullopt : std::optional<const CRhinoObject&>{*first};
    });
    getter.ProhibitObjectSnap(prohibited ? &*prohibited : nullptr);
    std::ranges::for_each(settings.distance, [&](double distance) { getter.ConstrainDistanceFromBasePoint(distance); });
    std::ranges::for_each(settings.draw_bounds, [&](const ON_BoundingBox& bounds) { getter.SetDynamicDrawBounds(bounds); });
    getter.SetDrawsShadedMeshes(settings.sets(rasm_rhino_drag_flags_shaded_meshes));
    getter.AddSnapPoints(static_cast<int>(settings.snap_points.size()), settings.snap_points.data());
    std::ranges::for_each(settings.construction_points, [&](const ON_3dPoint& point) { getter.AddConstructionPoint(point); });
    getter.PermitObjectSnap(permit(rasm_rhino_drag_flags_object_snap));
    getter.PermitOrthoSnap(permit(rasm_rhino_drag_flags_ortho));
    std::ranges::for_each(settings.sets(rasm_rhino_drag_flags_tracking_line) ? settings.base : std::nullopt, [&](const ON_3dPoint& base) { getter.DrawLineFromPoint(base, TRUE); });
    getter.PermitFromOption(permit(rasm_rhino_drag_flags_from));
    getter.PermitTabMode(settings.sets(rasm_rhino_drag_flags_tab));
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
        constraint_of(guide.constraint,
            [&guide] { return geometry_of<ON_Geometry>(guide.geometry).transform([](const ON_Geometry& lent) { return std::shared_ptr<const ON_Geometry>{std::shared_ptr<void>{}, &lent}; }); }),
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
        std::ranges::for_each(previewed(settings), [this](const CRhinoObject& object) { AppendObject(&object); });
    });
}

extern "C" rasm_rhino_status rasm_rhino_input_point_guide(void* getter, const rasm_rhino_point_guide* guide) noexcept {
    return boundary(
        [](CRhinoGetPoint& point, const rasm_rhino_point_guide& description) { return settings_of(description).and_then([&point](const Settings& settings) { return apply(settings, point); }); },
        borrowed(static_cast<CRhinoGetPoint*>(getter)),
        borrowed(guide));
}

}
