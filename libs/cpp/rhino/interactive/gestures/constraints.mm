#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <bit>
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

#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/status.hpp"
#include "rhino/interactive/gestures/drags.hpp"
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

using Freedom = std::variant<Open, Normal, Direction>;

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
                                            return geometric.geometry.visit([&]<typename Held>(const std::shared_ptr<const Held>& held) -> std::expected<Constraint, Refusal> {
                                                std::unique_ptr<Held, std::default_delete<ON_Object>> duplicate{held->Duplicate()};
                                                return duplicate && duplicate->Transform(outer) ? std::expected<Constraint, Refusal>{Geometric{
                                                                                                      .geometry = std::shared_ptr<const Held>{std::move(duplicate)},
                                                                                                      .offset = geometric.offset,
                                                                                                      .wire_density = geometric.wire_density,
                                                                                                      .face = geometric.face,
                                                                                                  }}
                                                                                                : std::unexpected{Refusal::invalid};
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

auto frame_of(const scene::Reader& reader, const rasm_rhino_motion& motion) -> std::optional<Frame> {
    if (scene::moves_plane(motion)) {
        return std::nullopt;
    }
    const ON_Plane plane = frame_at(reader, motion.plane, motion.origin);
    std::optional<Frame> frame{Frame{.plane = plane, .directions = {plane.xaxis, plane.yaxis, plane.zaxis}, .slots = {}, .count = static_cast<std::size_t>(std::popcount(motion.axes))}};
    std::ranges::copy(std::views::indices(scene::coordinates) | std::views::filter([mask = motion.axes](std::size_t axis) { return (mask & (1U << axis)) != 0U; }), frame->slots.begin());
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

auto freedom_of(const scene::Reader& reader, const rasm_rhino_motion& motion, const ON_3dPoint& handle) -> Freedom {
    const std::optional<Frame> frame = frame_of(reader, motion);
    if (!frame) {
        return Open{};
    }
    const std::span<const std::size_t> axes = frame->axes();
    const ON_3dPoint& origin = frame->plane.origin;
    const auto spanned = [&] {
        return axes.size() == 1U   ? Freedom{Direction{frame->directions[axes[0]]}}
               : axes.size() == 2U ? Freedom{Normal{ON_CrossProduct(frame->directions[axes[0]], frame->directions[axes[1]])}}
                                   : Freedom{Open{}};
    };
    switch (motion.kind) {
    case rasm_rhino_motion_kind_translate:
        return spanned();
    case rasm_rhino_motion_kind_rotate:
        return axes.size() == 1U ? Freedom{Normal{frame->directions[axes[0]]}} : Freedom{Open{}};
    case rasm_rhino_motion_kind_scale:
        return motion.components.count != 1U || axes.size() <= 1U ? spanned() : handle.DistanceTo(origin) <= ON_ZERO_TOLERANCE ? Freedom{Open{}} : Freedom{Direction{handle - origin}};
    case rasm_rhino_motion_kind_along: {
        const std::shared_ptr<const ON_Curve> rail = rail_of(reader, reader.rows().rails[motion.rail]);
        ON_Plane flat;
        return rail && rail->IsPlanar(&flat) ? Freedom{Normal{flat.zaxis}} : Freedom{Open{}};
    }
    }
    unreachable_enumerator();
}

auto motion_constraint_of(const scene::Reader& reader, const rasm_rhino_motion& motion, const ON_3dPoint& handle) -> Constraint {
    const std::optional<Frame> frame = frame_of(reader, motion);
    if (!frame) {
        return std::monostate{};
    }
    const std::span<const std::size_t> axes = frame->axes();
    const ON_3dPoint& origin = frame->plane.origin;
    const auto spanned = [&](const ON_3dPoint& point) {
        return axes.size() == 1U   ? Constraint{ON_Line{point, point + frame->directions[axes[0]]}}
               : axes.size() == 2U ? Constraint{ON_Plane{point, frame->directions[axes[0]], frame->directions[axes[1]]}}
                                   : Constraint{std::monostate{}};
    };
    switch (motion.kind) {
    case rasm_rhino_motion_kind_translate:
        return spanned(handle);
    case rasm_rhino_motion_kind_rotate: {
        if (axes.size() != 1U) {
            return std::monostate{};
        }
        const ON_3dVector& axis = frame->directions[axes[0]];
        const ON_3dPoint center = ON_Line{origin, origin + axis}.ClosestPointTo(handle);
        const double radius = center.DistanceTo(handle);
        return radius > ON_ZERO_TOLERANCE ? Constraint{ON_Circle{ON_Plane{center, axis}, radius}} : Constraint{ON_Plane{origin, axis}};
    }
    case rasm_rhino_motion_kind_scale:
        return motion.components.count == 1U && axes.size() > 1U ? (handle.DistanceTo(origin) > ON_ZERO_TOLERANCE ? Constraint{ON_Line{origin, handle}} : Constraint{std::monostate{}})
                                                                 : spanned(origin);
    case rasm_rhino_motion_kind_along: {
        std::shared_ptr<const ON_Curve> rail = rail_of(reader, reader.rows().rails[motion.rail]);
        return rail ? Constraint{Geometric{.geometry = std::move(rail)}} : Constraint{std::monostate{}};
    }
    }
    unreachable_enumerator();
}

auto shape_of(const scene::Reader& reader, std::span<const rasm_rhino_motion> motions, const ON_3dPoint& handle) -> Constraint {
    if (motions.size() <= 1U) {
        return motions.empty() ? Constraint{std::monostate{}} : motion_constraint_of(reader, motions.front(), handle);
    }
    const auto freedom = [&](const rasm_rhino_motion& motion) { return freedom_of(reader, motion, handle); };
    return std::ranges::fold_left(motions | std::views::drop(1) | std::views::transform(freedom),
                                  freedom(motions.front()),
                                  [](const Freedom& left, const Freedom& right) {
                                      return std::visit(Overloaded{
                                                            [](const Direction& first, const Direction& second) {
                                                                return first.vector.IsParallelTo(second.vector) != 0 ? Freedom{first} : Freedom{Normal{ON_CrossProduct(first.vector, second.vector)}};
                                                            },
                                                            [](const Direction& line, const Normal& plane) { return line.vector.IsPerpendicularTo(plane.vector) ? Freedom{plane} : Freedom{Open{}}; },
                                                            [](const Normal& plane, const Direction& line) { return line.vector.IsPerpendicularTo(plane.vector) ? Freedom{plane} : Freedom{Open{}}; },
                                                            [](const Normal& first, const Normal& second) { return first.vector.IsParallelTo(second.vector) != 0 ? Freedom{first} : Freedom{Open{}}; },
                                                            [](const auto&, const auto&) { return Freedom{Open{}}; },
                                                        },
                                                        left,
                                                        right);
                                  })
        .visit(Overloaded{
            [](Open) { return Constraint{std::monostate{}}; },
            [&handle](const Normal& normal) { return Constraint{ON_Plane{handle, normal.vector}}; },
            [&handle](const Direction& direction) { return Constraint{ON_Line{handle, handle + direction.vector}}; },
        });
}

auto drag_constraint_of(const scene::Reader& reader, const rasm_rhino_drag& drag, const ON_Xform& outer, const ON_Xform& motions, const ON_3dPoint& start) -> std::expected<Constraint, Refusal> {
    const rasm_rhino_constraint& stated = drag.constraint;
    const rasm_rhino_constraint_data& data = stated.data;
    const auto to_outer = [&outer](auto shape) { return transform_constraint(Constraint{std::move(shape)}, outer); };
    switch (stated.kind) {
    case rasm_rhino_constraint_kind_none:
        return transform_constraint(shape_of(reader, scene::slice(reader.rows().motions, drag.motions), motions.Inverse() * start), motions);
    case rasm_rhino_constraint_kind_line:
        return line_of(data.line).and_then(to_outer);
    case rasm_rhino_constraint_kind_arc:
        return arc_of(data.arc).and_then(to_outer);
    case rasm_rhino_constraint_kind_circle:
        return circle_of(data.circle).and_then(to_outer);
    case rasm_rhino_constraint_kind_plane:
        return plane_of(data.plane).and_then(to_outer);
    case rasm_rhino_constraint_kind_sphere:
        return sphere_of(data.sphere).and_then(to_outer);
    case rasm_rhino_constraint_kind_cylinder:
        return cylinder_of(data.cylinder).and_then(to_outer);
    case rasm_rhino_constraint_kind_geometry:
        return to_outer(Geometric{.geometry = reader.rows().geometries[data.geometry], .offset = stated.offset, .wire_density = stated.wire_density, .face = stated.face});
    case rasm_rhino_constraint_kind_construction_plane:
        return Construction_plane{};
    case rasm_rhino_constraint_kind_target_plane:
        return Target_plane{};
    case rasm_rhino_constraint_kind_virtual_plane:
        return plane_of(data.plane).and_then([&to_outer](const ON_Plane& plane) { return to_outer(Virtual_plane{.plane = plane}); });
    }
    unreachable_enumerator();
}

}

// --- [CONSTRAINTS]

auto settings_of(const scene::Reader& reader, const ON_Xform& outer, const ON_Xform& motions, const ON_3dPoint& start, std::uint32_t document) -> std::expected<Settings, Refusal> {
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
                drag_constraint_of(reader, drag, outer, motions, start),
                drag.base_object.document == CRhinoDoc::NullRuntimeSerialNumber ? std::expected<std::optional<CRhinoObjRef>, Refusal>{std::nullopt}
                                                                                : object_of(drag.base_object).transform([](const CRhinoObject& held) { return std::optional{CRhinoObjRef{&held}}; }));
        })
        .value_or(Settings{});
}

auto closest(const Settings& settings, const ON_3dPoint& point, const CRhinoViewport& viewport) -> ON_3dPoint {
    return settings.constraint.visit(Overloaded{
        [&point](std::monostate) { return point; },
        [&point]<typename Shape>(const Shape& shape) { return shape.ClosestPointTo(point); },
        [&point](const Geometric& geometric) {
            const auto lifted = [&geometric](const ON_3dPoint& found, ON_3dVector normal) { return normal.Unitize() ? found + (geometric.offset * normal) : found; };
            return geometric.geometry
                .visit(Overloaded{
                    [&point](const std::shared_ptr<const ON_Curve>& curve) {
                        double parameter = 0.0;
                        return require(curve->GetClosestPoint(point, &parameter), Refusal::missing).transform([&] { return curve->PointAt(parameter); });
                    },
                    [&point](const std::shared_ptr<const ON_Surface>& surface) {
                        ON_2dPoint uv = ON_2dPoint::Origin;
                        return require(surface->GetClosestPoint(point, &uv.x, &uv.y), Refusal::missing).transform([&] { return surface->PointAt(uv.x, uv.y); });
                    },
                    [&](const std::shared_ptr<const ON_Brep>& brep) {
                        ON_2dPoint uv = ON_2dPoint::Origin;
                        ON_COMPONENT_INDEX component;
                        ON_3dPoint found = point;
                        const ON_BrepFace* const face = brep->Face(geometric.face);
                        return face != nullptr ? require(RhinoBrepFaceClosestPoint(*face, point, &uv.x, &uv.y), Refusal::missing).transform([&] { return face->PointAt(uv.x, uv.y); })
                                               : require(RhinoBrepClosestPoint(*brep, point, &component, &uv.x, &uv.y, &found), Refusal::missing).transform([&] { return found; });
                    },
                    [&](const std::shared_ptr<const ON_Mesh>& mesh) {
                        ON_MESH_POINT found;
                        ON_3dVector normal = ON_3dVector::ZeroVector;
                        return require(mesh->GetClosestPoint(point, &found), Refusal::missing).transform([&] {
                            return lifted(found.m_P,
                                          found.m_face_index >= 0 && mesh->m_F[found.m_face_index].ComputeFaceNormal(ON_3dPointListRef{mesh.get()}, normal) ? normal : ON_3dVector::ZeroVector);
                        });
                    },
                    [&](const std::shared_ptr<const ON_SubD>& subd) {
                        ON_SubDComponentParameter at;
                        ON_3dPoint found;
                        ON_SurfaceValues values;
                        return require(subd->GetClosestPoint(point, at, found), Refusal::missing).transform([&] {
                            return lifted(found, subd->EvaluateSurface(at, 1U, values) ? ON_CrossProduct(values.Derivative(1U, 0U), values.Derivative(0U, 1U)) : ON_3dVector::ZeroVector);
                        });
                    },
                    [](const auto&) -> std::expected<ON_3dPoint, Refusal> { return std::unexpected{Refusal::unsupported}; },
                })
                .value_or(point);
        },
        [&](Construction_plane) {
            const ON_Plane& plane = viewport.ConstructionPlane().m_plane;
            return ON_Plane{magic_enum::enum_flags_test(settings.flags, rasm_rhino_drag_flags_through_base) ? settings.base.value_or(plane.origin) : plane.origin, plane.xaxis, plane.yaxis}
                .ClosestPointTo(point);
        },
        [&](Target_plane) { return ON_Plane{viewport.VP().TargetPoint(), viewport.VP().CameraZ()}.ClosestPointTo(point); },
        [&point](const Virtual_plane& plane) { return plane.plane.ClosestPointTo(point); },
    });
}

// --- [GETTERS]

namespace {

auto apply_constraints(const Settings& settings, CRhinoGetPoint& getter) -> void {
    const auto flag = [mask = settings.flags](rasm_rhino_drag_flags bit) { return magic_enum::enum_flags_test(mask, bit); };
    const auto permits = [&flag](rasm_rhino_drag_flags bit) -> BOOL32 { return flag(bit) ? TRUE : FALSE; };
    settings.constraint.visit(Overloaded{
        [](std::monostate) {},
        [&getter]<typename Shape>(const Shape& shape) { getter.Constrain(shape); },
        [&](const ON_Plane& plane) { getter.Constrain(plane, settings.elevator != 0); },
        [&getter, off = flag(rasm_rhino_drag_flags_off_object)](const Geometric& geometric) {
            geometric.geometry.visit(Overloaded{
                [&getter, off](const std::shared_ptr<const ON_Curve>& curve) { getter.Constrain(*curve, off); },
                [&getter, off](const std::shared_ptr<const ON_Surface>& surface) { getter.Constrain(*surface, off); },
                [&getter, &geometric, off](const std::shared_ptr<const ON_Brep>& brep) { getter.Constrain(*brep, geometric.wire_density, geometric.face, off); },
                [&getter, &geometric, off](const std::shared_ptr<const ON_Mesh>& mesh) { getter.ConstrainEx(*mesh, off, geometric.offset); },
                [&getter, &geometric, off](const std::shared_ptr<const ON_SubD>& subd) { getter.ConstrainEx(*subd, off, geometric.offset); },
                [](const auto&) {},
            });
        },
        [&](Construction_plane) { getter.ConstrainToConstructionPlane(flag(rasm_rhino_drag_flags_through_base), flag(rasm_rhino_drag_flags_projects_snaps)); },
        [&getter](Target_plane) { getter.ConstrainToTargetPlane(); },
        [&getter](const Virtual_plane& virtual_plane) { getter.ConstrainToVirtualCPlaneIntersection(virtual_plane.plane); },
    });
    if (settings.base_object) {
        getter.SetBaseObjRef(*settings.base_object);
    }
    if (settings.distance) {
        getter.ConstrainDistanceFromBasePoint(*settings.distance);
    }
    getter.AddSnapPoints(static_cast<int>(settings.snap_points.size()), settings.snap_points.data());
    for (const ON_3dPoint& point : settings.construction_points) {
        getter.AddConstructionPoint(point);
    }
    getter.PermitObjectSnap(permits(rasm_rhino_drag_flags_object_snap));
    getter.PermitOrthoSnap(permits(rasm_rhino_drag_flags_ortho));
    if (settings.base && flag(rasm_rhino_drag_flags_tracking_line)) {
        getter.DrawLineFromPoint(*settings.base, TRUE);
    }
    getter.PermitFromOption(permits(rasm_rhino_drag_flags_from));
    getter.PermitTabMode(flag(rasm_rhino_drag_flags_tab));
    getter.EnableCurveSnapTangentBar(permits(rasm_rhino_drag_flags_curve_marks));
    getter.EnableCurveSnapPerpBar(permits(rasm_rhino_drag_flags_curve_marks));
    getter.EnableCurveSnapArrow(permits(rasm_rhino_drag_flags_curve_marks));
    getter.PermitElevatorMode(settings.elevator);
}

}

auto apply(const Settings& settings, CRhinoGetPoint& getter) -> void {
    apply_constraints(settings, getter);
    if (settings.base) {
        getter.SetBasePoint(*settings.base, true);
    }
}

auto apply(const Settings& settings, CRhinoGetXform& getter) -> void {
    apply_constraints(settings, getter);
    if (settings.base) {
        getter.SetBasePoint(*settings.base, true);
    }
    for (const CRhinoObjRef& preview : settings.previews) {
        if (const CRhinoObject* const object = preview.Object()) {
            getter.AppendObject(object);
        }
    }
}

auto apply(const Settings& settings, CRhinoGripUserInterfaceObject& grip) -> void {
    grip.ClearConstraints();
    grip.ClearSnapPoints();
    settings.constraint.visit(Overloaded{
        [&grip]<typename Shape>(const Shape& shape)
            requires requires { grip.Constrain(shape); }
        { grip.Constrain(shape); },
        [&grip](const Geometric& geometric) {
            if (const auto curve = scene::cast<ON_Curve>(geometric.geometry)) {
                grip.Constrain(curve->get());
            }
        },
        [](const auto&) {},
    });
    grip.PermitObjectSnap(magic_enum::enum_flags_test(settings.flags, rasm_rhino_drag_flags_object_snap));
    grip.AddSnapPoints(static_cast<int>(settings.snap_points.size()), settings.snap_points.data());
}

}
