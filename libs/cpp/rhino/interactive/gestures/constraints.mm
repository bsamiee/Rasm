#include "rhino/interactive/gestures/constraints.hpp"

#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/interactive/gestures/solvers.hpp"
#include "rhino/interactive/gestures/transforms.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/geometry.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"

namespace rhino::interactive::gestures {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Normal {
    ON_3dVector vector;
};

struct Direction {
    ON_3dVector vector;
};

struct Freedom final : std::variant<std::monostate, Normal, Direction> {
    using variant::variant;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TRANSFORMING]

auto transform_constraint(Constraint constraint, const ON_Xform& outer) -> std::expected<Constraint, values::Rhino_error> {
    const auto move = values::Overloaded{
        [&outer](values::One_of<ON_Line, ON_Arc, ON_Circle, ON_Plane, ON_Sphere> auto& shape) { return shape.Transform(outer); },
        [](values::One_of<std::monostate, Construction_plane, Target_plane> auto&) static { return true; },
        [&outer](Virtual_plane& held) { return held.plane.Transform(outer); },
        [&outer](ON_Cylinder& cylinder) {
            const ON_3dVector along = outer * cylinder.circle.plane.zaxis;
            const double stretch = cylinder.circle.Transform(outer) ? along * cylinder.circle.plane.zaxis : 0.0;
            const auto [low, high] = std::ranges::minmax({stretch * cylinder.height[0], stretch * cylinder.height[1]});
            cylinder.height[0] = low;
            cylinder.height[1] = high;
            return std::isnormal(stretch);
        },
        [&outer](Geometric& geometric) {
            std::unique_ptr<ON_Geometry> duplicate{geometric.shape->Duplicate()};
            const bool moved = duplicate && duplicate->Transform(outer);
            geometric.shape = std::move(duplicate);
            return moved;
        }
    };
    return values::filled(std::move(constraint), values::Rhino_error::invalid, [&](Constraint& held) { return outer.IsIdentity() || held.visit<bool>(move); });
}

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

auto constraint_of(const rhino_motion& motion, const Motion_start& start, const ON_3dPoint& handle) -> std::expected<Constraint, values::Rhino_error> {
    return values::visit_enumerator(motion.kind,
        values::Overloaded{
            [&](values::One_of<magic_enum::enum_constant<rhino_motion_kind_translate>, magic_enum::enum_constant<rhino_motion_kind_outward>> auto)
                -> std::expected<Constraint, values::Rhino_error> { return spanned(start.frame, handle); },
            [&](magic_enum::enum_constant<rhino_motion_kind_rotate>) -> std::expected<Constraint, values::Rhino_error> {
                return start.frame.count == 1U ? circled(start.frame, handle) : Constraint{};
            },
            [&](magic_enum::enum_constant<rhino_motion_kind_scale>) -> std::expected<Constraint, values::Rhino_error> {
                const ON_3dPoint& origin = start.frame.plane.origin;
                return motion.components.count != 1U || start.frame.count <= 1U ? spanned(start.frame, origin)
                       : handle.DistanceTo(origin) > ON_ZERO_TOLERANCE          ? Constraint{ON_Line{origin, handle}}
                                                                                : Constraint{};
            },
            [&](magic_enum::enum_constant<rhino_motion_kind_along>) -> std::expected<Constraint, values::Rhino_error> {
                return start.track.transform([](const scene::Track& track) static { return Constraint{Geometric{.shape = track.curve}}; }).value_or(Constraint{});
            }
        });
}

auto freedom_of(const Constraint& constraint) -> Freedom {
    return constraint.visit<Freedom>(values::Overloaded{
        [](const ON_Line& line) { return Direction{line.Direction()}; },
        [](const ON_Plane& plane) { return Normal{plane.zaxis}; },
        [](const std::derived_from<ON_Circle> auto& circle) { return Normal{circle.plane.zaxis}; },
        [](const Geometric& geometric) {
            ON_Plane flat;
            return values::borrowed(ON_Curve::Cast(geometric.shape.get()))
                .transform([&flat](const ON_Curve& curve) { return curve.IsPlanar(&flat) ? Freedom{Normal{flat.zaxis}} : Freedom{}; })
                .value_or(Freedom{});
        },
        [](const values::One_of<std::monostate, ON_Sphere, ON_Cylinder, Construction_plane, Target_plane, Virtual_plane> auto&) { return std::monostate{}; }
    });
}

auto joined(const Freedom& first, const Freedom& second) -> Freedom {
    static constexpr auto spanning = [](const Normal& plane, const Direction& line) static { return line.vector.IsPerpendicularTo(plane.vector) ? Freedom{plane} : Freedom{}; };
    return std::visit<Freedom>(
        values::Overloaded{
            [](const Direction& left, const Direction& right) { return left.vector.IsParallelTo(right.vector) != 0 ? Freedom{left} : Freedom{Normal{ON_CrossProduct(left.vector, right.vector)}}; },
            spanning,
            [](const Direction& line, const Normal& plane) { return spanning(plane, line); },
            [](const Normal& left, const Normal& right) { return left.vector.IsParallelTo(right.vector) != 0 ? Freedom{left} : Freedom{}; },
            [](std::monostate, const values::One_of<std::monostate, Direction, Normal> auto&) static { return Freedom{}; },
            [](const values::One_of<Direction, Normal> auto&, std::monostate) static { return Freedom{}; }
        },
        first,
        second);
}

auto shape_of(std::span<const rhino_motion> motions, std::span<const Motion_start> starts, const ON_3dPoint& handle) -> std::expected<Constraint, values::Rhino_error> {
    const auto shared = [&] {
        const auto freedoms =
            std::views::zip_transform([&handle](const rhino_motion& motion, const Motion_start& start) { return constraint_of(motion, start, handle).transform(freedom_of); }, motions, starts);
        return std::ranges::fold_left_first(freedoms, [](const auto& first, const auto& next) { return values::build_from(joined, first, next); })
            .value_or(Freedom{})
            .transform([&handle](const Freedom& span) {
                return span.visit<Constraint>(values::Overloaded{
                    [](std::monostate) { return Constraint{}; },
                    [&handle](const Normal& normal) { return ON_Plane{handle, normal.vector}; },
                    [&handle](const Direction& direction) { return ON_Line{handle, handle + direction.vector}; }
                });
            });
    };
    return motions.size() == 1U ? constraint_of(motions.front(), starts.front(), handle) : shared();
}

}

// --- [DECODING]

auto bounds_of(std::optional<const rhino_bounding_box&> stated) -> std::expected<std::optional<ON_BoundingBox>, values::Rhino_error> {
    return values::decode_optional(stated, [](const rhino_bounding_box& box) static { return values::check(std::bit_cast<ON_BoundingBox>(box)); });
}

// --- [SHAPES]

auto settings_of(const scene::Reader& reader, std::span<const Motion_start> starts, const ON_Xform& motions, const ON_3dPoint& start, std::uint32_t document)
    -> std::expected<Settings, values::Rhino_error> {
    const scene::Rows& rows = reader.rows();
    const ON_Xform outer = motions * framing_of(reader);
    const auto moved = [&outer](Constraint constraint) { return transform_constraint(std::move(constraint), outer); };
    return scene::drag_of(rows, reader.part())
        .transform([&](const rhino_drag& drag) {
            return values::build_from(
                [&](Constraint constraint, std::optional<CRhinoObjRef> base_object, std::optional<ON_BoundingBox> bounds) {
                    const auto points = [&](rhino_range places) { return places_of(reader, places) | std::views::transform([&outer](const ON_3dPoint& point) { return outer * point; }); };
                    const auto base = points(drag.base);
                    return Settings{
                        .constraint = std::move(constraint),
                        .base = base.empty() ? std::nullopt : std::optional{base.front()},
                        .base_object = std::move(base_object),
                        .distance = drag.distance.count == 0U ? std::nullopt : std::optional{evaluate(reader, rows.scalars[drag.distance.first])},
                        .excluded =
                            drag.excluded.document == CRhinoDoc::NullRuntimeSerialNumber ? std::nullopt : std::optional{CRhinoObjRef{drag.excluded.document, std::bit_cast<ON_UUID>(drag.excluded.id)}},
                        .draw_bounds = bounds,
                        .snap_points = points(drag.snap_points) | std::ranges::to<std::vector>(),
                        .construction_points = points(drag.construction_points) | std::ranges::to<std::vector>(),
                        .previews = scene::slice(rows.objects, drag.previews)
                                    | std::views::transform([document](const ON_UUID& id) { return values::borrowed(CRhinoObject::FromId(document, id)); })
                                    | std::views::join
                                    | std::views::transform([](const CRhinoObject& object) { return CRhinoObjRef{&object}; })
                                    | std::ranges::to<std::vector>(),
                        .flags = drag.flags,
                        .elevator = drag.elevator
                    };
                },
                drag.constraint.kind == rhino_constraint_kind_none
                    ? shape_of(scene::slice(rows.motions, drag.motions), starts, start).and_then([&motions](Constraint shape) { return transform_constraint(std::move(shape), motions); })
                    : constraint_of(drag.constraint,
                          [&] {
                              return std::expected<std::shared_ptr<const ON_Geometry>, values::Rhino_error>{rows.geometries[drag.constraint.data.geometry].visit<std::shared_ptr<const ON_Geometry>>(
                                  [](const auto& geometry) { return geometry; })};
                          })
                          .and_then(moved),
                values::reference_of(drag.base_object),
                bounds_of(magic_enum::enum_flags_test(drag.flags, rhino_drag_flags_draw_bounds) ? std::optional<const rhino_bounding_box&>{drag.draw_bounds} : std::nullopt)
                    .and_then([&outer](std::optional<ON_BoundingBox> bounds) {
                        return values::require(!bounds || bounds->Transform(outer), values::Rhino_error::invalid).transform([&bounds] { return bounds; });
                    }));
        })
        .value_or(Settings{});
}

// --- [GETTERS]

Snap_exclusions::Snap_exclusions(const Settings& settings) {
    const auto named = std::views::filter([](const CRhinoObjRef& object) { return object.ObjectUuid() != ON_nil_uuid; });
    std::ranges::for_each(std::views::concat(std::ranges::ref_view{settings.excluded}, settings.previews) | named,
        [this](const CRhinoObjRef& object) { objects_[object.DocumentRuntimeSerialNumber()].insert(object.ObjectUuid()); });
}

auto Snap_exclusions::allows(const CRhinoSnapEvent& snap) const -> bool {
    const auto excludes = [&](const CRhinoObjRef& reference) {
        const auto document = objects_.find(reference.DocumentRuntimeSerialNumber());
        return document != objects_.end() && document->second.contains(reference.ObjectUuid());
    };
    return objects_.empty() || !Snap_mark::observed(snap) || !(excludes(snap.m_objref) || excludes(snap.m_second_objref));
}

namespace {

auto apply_constraint(const Settings& settings, CRhinoGetPoint& getter) -> std::expected<void, values::Rhino_error> {
    const bool off = settings.sets(rhino_drag_flags_off_object);
    return settings.constraint.visit<std::expected<void, values::Rhino_error>>(values::Overloaded{
        [](std::monostate) { return std::expected<void, values::Rhino_error>{}; },
        [&getter]<typename Shape>(const Shape& shape) { return values::require(getter.Constrain(shape), values::Rhino_error::declined); },
        [&getter, &settings](const ON_Plane& plane) { return values::require(getter.Constrain(plane, settings.elevator != 0), values::Rhino_error::declined); },
        [&](const Geometric& geometric) {
            const ON_Geometry& geometry = *geometric.shape;
            const bool offset = std::fabs(geometric.offset) > 0.0;
            const bool has_face = geometric.face >= 0;
            const bool has_isocurves = geometric.wire_density >= 0;
            const auto plain = [&](const auto& held) {
                return values::require(!offset && !has_face && !has_isocurves, values::Rhino_error::unsupported).and_then([&] {
                    return values::require(getter.Constrain(held, off), values::Rhino_error::declined);
                });
            };
            const auto with_offset = [&](const auto& held) {
                return values::require(!has_face && !has_isocurves, values::Rhino_error::unsupported).and_then([&] {
                    return values::require(offset ? getter.ConstrainEx(held, off, geometric.offset) : getter.Constrain(held, off), values::Rhino_error::declined);
                });
            };
            const auto face = [&](const ON_BrepFace& held) {
                return values::require(!offset && !has_face, values::Rhino_error::unsupported).and_then([&] {
                    return values::require(getter.Constrain(held, geometric.wire_density, off), values::Rhino_error::declined);
                });
            };
            const auto brep = [&](const ON_Brep& held) {
                return values::require(!offset, values::Rhino_error::unsupported)
                    .and_then([&] { return values::require(geometric.face < held.m_F.Count(), values::Rhino_error::out_of_range); })
                    .and_then([&] { return values::require(getter.Constrain(held, geometric.wire_density, geometric.face, off), values::Rhino_error::declined); });
            };
            return values::borrowed(ON_Curve::Cast(&geometry))
                .transform(plain)
                .or_else([&] { return values::borrowed(ON_BrepFace::Cast(&geometry)).transform(face); })
                .or_else([&] { return values::borrowed(ON_Surface::Cast(&geometry)).transform(plain); })
                .or_else([&] { return values::borrowed(ON_Brep::Cast(&geometry)).transform(brep); })
                .or_else([&] { return values::borrowed(ON_Mesh::Cast(&geometry)).transform(with_offset); })
                .or_else([&] { return values::borrowed(ON_SubD::Cast(&geometry)).transform(with_offset); })
                .value_or(std::unexpected{values::Rhino_error::mismatched});
        },
        [&](Construction_plane) {
            return values::require(getter.ConstrainToConstructionPlane(settings.sets(rhino_drag_flags_through_base), settings.sets(rhino_drag_flags_projects_snaps)), values::Rhino_error::declined);
        },
        [&getter](Target_plane) { return values::require(getter.ConstrainToTargetPlane(), values::Rhino_error::declined); },
        [&getter](const Virtual_plane& plane) { return values::require(getter.ConstrainToVirtualCPlaneIntersection(plane.plane), values::Rhino_error::declined); }
    });
}

auto previewed(const Settings& settings [[clang::lifetimebound]]) {
    return settings.previews | std::views::transform([](const CRhinoObjRef& preview) { return values::borrowed(preview.Object()); }) | std::views::join;
}

auto point_aids(const Settings& settings, CRhinoGetPoint& getter) -> void {
    std::ranges::for_each(settings.base_object, [&](const CRhinoObjRef& object) { getter.SetBaseObjRef(object); });
    const auto prohibited = settings.excluded.and_then([](const CRhinoObjRef& object) { return values::borrowed(object.Object()); }).or_else([&settings] {
        auto previews = previewed(settings);
        const auto first = previews.begin();
        return first == previews.end() ? std::nullopt : std::optional<const CRhinoObject&>{*first};
    });
    getter.ProhibitObjectSnap(prohibited ? &*prohibited : nullptr);
    std::ranges::for_each(settings.draw_bounds, [&](const ON_BoundingBox& bounds) { getter.SetDynamicDrawBounds(bounds); });
    getter.SetDrawsShadedMeshes(settings.sets(rhino_drag_flags_shaded_meshes));
}

auto permits(const Settings& settings, CRhinoGetPoint& getter) -> void {
    const auto permit = [&settings](rhino_drag_flags bit) -> BOOL32 { return settings.sets(bit) ? TRUE : FALSE; };
    std::ranges::for_each(settings.distance, [&](double distance) { getter.ConstrainDistanceFromBasePoint(distance); });
    getter.AddSnapPoints(static_cast<int>(settings.snap_points.size()), settings.snap_points.data());
    std::ranges::for_each(settings.construction_points, [&](const ON_3dPoint& point) { getter.AddConstructionPoint(point); });
    getter.PermitObjectSnap(permit(rhino_drag_flags_object_snap));
    getter.PermitOrthoSnap(permit(rhino_drag_flags_ortho));
    auto tracking = std::ranges::ref_view{settings.base} | std::views::filter([&settings](const ON_3dPoint&) { return settings.sets(rhino_drag_flags_tracking_line); });
    std::ranges::for_each(tracking, [&getter](const ON_3dPoint& base) { getter.DrawLineFromPoint(base, TRUE); });
    getter.PermitFromOption(permit(rhino_drag_flags_from));
    getter.PermitTabMode(settings.sets(rhino_drag_flags_tab));
    const auto curve_marks = permit(rhino_drag_flags_curve_marks);
    getter.EnableCurveSnapTangentBar(curve_marks);
    getter.EnableCurveSnapPerpBar(curve_marks);
    getter.EnableCurveSnapArrow(curve_marks);
    getter.PermitElevatorMode(settings.elevator);
}

}

auto aid(const Settings& settings, CRhinoGetPoint& getter) -> std::expected<void, values::Rhino_error> {
    return apply_constraint(settings, getter).transform([&] { point_aids(settings, getter); });
}

Defined_drag::Defined_drag(Subject& subject)
    : subject_{subject} {
    AcceptNumber(true);
    ConstrainDistanceFromBasePoint(0.0);
    const Settings defaults{};
    point_aids(defaults, *this);
    permits(defaults, *this);
    SetCommandPrompt(subject.prompt());
}

auto apply(const Settings& settings, CRhinoGetPoint& getter) -> std::expected<void, values::Rhino_error> {
    std::ranges::for_each(settings.base, [&](const ON_3dPoint& base) { getter.SetBasePoint(base, true); });
    return aid(settings, getter).transform([&] { permits(settings, getter); });
}

auto add_previews(const Settings& settings, CRhinoXformObjectList& previews) -> void {
    const auto whole = [](const CRhinoObjRef& preview) static { return preview.GeometryComponentIndex() == ON_COMPONENT_INDEX::UnsetComponentIndex; };
    std::ranges::for_each(settings.previews | std::views::filter(whole), [&](const CRhinoObjRef& preview) { previews.AddObject(preview, true); });
}

auto Defined_drag::configure(const Settings& settings) -> std::expected<void, values::Rhino_error> {
    return apply(settings, *this).transform([&] {
        exclusions_ = Snap_exclusions{settings};
        CRhinoXformObjectList previews;
        add_previews(settings, previews);
        AppendObjects(previews);
    });
}

// --- [DIRECT INPUT]

namespace {

auto pierce(const ON_Line& sight, const ON_Plane& plane) -> std::optional<ON_3dPoint> {
    double parameter{};
    return ON_Intersect(sight, plane, &parameter) && parameter >= 0.0 ? std::optional{sight.PointAt(parameter)} : std::nullopt;
}

auto near_of(const ON_Line& sight, std::span<const ON_3dPoint> points, std::optional<ON_3dPoint> toward) -> std::optional<ON_3dPoint> {
    const auto distance = [&](const ON_3dPoint& point) {
        double parameter{};
        return !point.IsValid() || !sight.ClosestPointTo(point, &parameter) || parameter < 0.0 ? std::numeric_limits<double>::infinity() : toward ? toward->DistanceTo(point) : parameter;
    };
    const auto nearest = std::ranges::min_element(points, {}, distance);
    return nearest != points.end() && std::isfinite(distance(*nearest)) ? std::optional{*nearest} : std::nullopt;
}

auto closest_geometry(const ON_Geometry& geometry, const ON_Line& sight, std::optional<ON_3dPoint> snapped) -> std::optional<ON_3dPoint> {
    const auto curve = values::borrowed(ON_Curve::Cast(&geometry));
    const auto brep = values::borrowed(ON_Brep::Cast(&geometry));
    const auto nearest = [&](const ON_3dPoint& point) {
        ON_2dPoint uv{};
        ON_3dPoint projected;
        return curve.and_then([&](const ON_Curve& path) {
            return path.GetClosestPoint(point, &uv.x) ? std::optional{path.PointAt(uv.x)} : std::nullopt;
        }).or_else([&] {
            return brep.and_then([&](const ON_Brep& solid) {
                return RhinoBrepClosestPoint(solid, point, nullptr, &uv.x, &uv.y, &projected) ? std::optional{projected} : std::nullopt;
            });
        }).or_else([&] {
            return values::borrowed(ON_Surface::Cast(&geometry)).and_then([&](const ON_Surface& surface) {
                return surface.GetClosestPoint(point, &uv.x, &uv.y) ? std::optional{surface.PointAt(uv.x, uv.y)} : std::nullopt;
            });
        });
    };
    const auto toward_ray = [&] -> std::optional<ON_3dPoint> {
        ON_NurbsCurve path;
        ON_SimpleArray<const ON_Geometry*> shapes;
        shapes.Append(&geometry);
        int index{};
        ON_COMPONENT_INDEX component;
        double ray_parameter{};
        ON_2dPoint uv{};
        const auto placed = [&] {
            const ON_Geometry* const selected = brep ? brep->BrepComponent(component) : &geometry;
            return values::borrowed(ON_Curve::Cast(selected))
                .transform([&](const ON_Curve& edge) { return edge.PointAt(uv.x); })
                .or_else([&] { return values::borrowed(ON_Surface::Cast(selected)).transform([&](const ON_Surface& face) { return face.PointAt(uv.x, uv.y); }); })
                .or_else([&] { return values::borrowed(ON_Point::Cast(selected)).transform([](const ON_Point& point) static { return point.point; }); });
        };
        return ON_LineCurve{sight}.GetNurbForm(path) != 0 && RhinoGetClosestPoint(path, ray_parameter, shapes, index, component, uv.x, uv.y) ? placed() : std::nullopt;
    };
    return snapped ? nearest(*snapped) : toward_ray();
}

}

auto direct_constraint(const Settings& settings) -> std::expected<void, values::Rhino_error> {
    const bool fixed_distance = settings.fixed_distance().has_value();
    const bool supported = settings.constraint.visit(values::Overloaded{
        [&settings, fixed_distance](const Geometric& geometry) {
            return geometry.shape
                   && (ON_Curve::Cast(geometry.shape.get()) != nullptr
                       || (settings.sets(rhino_drag_flags_off_object) && (ON_Brep::Cast(geometry.shape.get()) != nullptr || ON_Surface::Cast(geometry.shape.get()) != nullptr)))
                   && !fixed_distance && !std::islessgreater(geometry.offset, 0.0) && geometry.face < 0 && geometry.wire_density < 0;
        },
        [fixed_distance](const values::One_of<ON_Arc, ON_Circle, ON_Sphere, ON_Cylinder> auto&) { return !fixed_distance; },
        [](const values::One_of<std::monostate, ON_Line, ON_Plane, Construction_plane, Target_plane, Virtual_plane> auto&) static { return true; }
    });
    return values::require(supported, values::Rhino_error::unsupported);
}

auto projected_point(const Settings& settings, const CRhinoViewport& viewport, const ON_Line& sight, std::optional<ON_3dPoint> snapped) -> std::expected<ON_3dPoint, values::Rhino_error> {
    const CRhinoAppSettings& aids = RhinoApp().AppSettings();
    const auto sphere = settings.fixed_distance().transform([&settings](double distance) { return ON_Sphere{*settings.base, distance}; });
    const auto closest = [&](const ON_Line& line) -> std::optional<ON_3dPoint> {
        return snapped.transform([&line](const ON_3dPoint& point) { return line.ClosestPointTo(point); }).or_else([&] {
            double on_line{};
            double on_sight{};
            return ON_Intersect(line, sight, &on_line, &on_sight) && on_sight >= 0.0 ? std::optional{line.PointAt(on_line)} : std::nullopt;
        });
    };
    const auto round = [&](const std::derived_from<ON_Circle> auto& shape) {
        return (snapped ? snapped : pierce(sight, shape.plane)).transform([&](const ON_3dPoint& point) { return shape.ClosestPointTo(point); }).or_else([&] {
            return closest_geometry(ON_ArcCurve{shape}, sight, std::nullopt);
        });
    };
    const auto curved = [&](const values::One_of<ON_Sphere, ON_Cylinder> auto& shape) -> std::optional<ON_3dPoint> {
        std::array<ON_3dPoint, 2> hits{};
        const int count = ON_Intersect(sight, shape, hits[0], hits[1]);
        return snapped      ? std::optional{shape.ClosestPointTo(*snapped)}
               : count == 0 ? near_of(sight, std::span{hits}.last(1U), {})
               : count == 3 ? std::optional{sight.ClosestPointTo(settings.anchor.value_or(sight.from))}
                            : near_of(sight, std::span{hits}.first(static_cast<std::size_t>(count)), settings.anchor);
    };
    const auto line = [&](const ON_Line& constraint) -> std::optional<ON_3dPoint> {
        return closest(constraint).and_then([&](const ON_3dPoint& point) {
            const auto limited = [&](const ON_Sphere& reach) {
                std::array<ON_3dPoint, 2> hits{};
                const int count = ON_Intersect(constraint, reach, hits[0], hits[1]);
                return near_of(sight, std::span{hits}.first(static_cast<std::size_t>(count)), point);
            };
            return sphere.and_then(limited).or_else([&]() -> std::optional<ON_3dPoint> { return sphere ? std::nullopt : std::optional{point}; });
        });
    };
    const auto plane = [&](const ON_Plane& constraint) -> std::optional<ON_3dPoint> {
        const auto ortho = [&](const ON_3dPoint& point) {
            const auto base = constraint.ClosestPointTo(*settings.base);
            const ON_3dVector travel = point - base;
            const double angle = std::atan2(travel * constraint.yaxis, travel * constraint.xaxis);
            const double turn = stepped(angle, aids.ModelAidSettings().m_ortho_angle);
            ON_3dVector direction = constraint.xaxis;
            direction.Rotate(turn, constraint.zaxis);
            return base + (travel * direction) * direction;
        };
        const auto limited = [&] {
            ON_Circle ring;
            const int count = ON_Intersect(constraint, *sphere, ring);
            return count == 2 ? round(ring) : count == 1 ? std::optional{ring.Center()} : std::nullopt;
        };
        const bool orthogonal = settings.base && settings.sets(rhino_drag_flags_ortho) && aids.Ortho();
        const auto point = [&] { return pierce(sight, constraint).transform([&](const ON_3dPoint& hit) { return orthogonal ? ortho(hit) : hit; }); };
        return sphere ? limited() : snapped.transform([&constraint](const ON_3dPoint& snap) { return constraint.ClosestPointTo(snap); }).or_else(point);
    };
    const ON_Viewport& view = viewport.VP();
    const ON_Plane target{view.TargetPoint(), view.CameraZ()};
    const auto point = settings.constraint.visit<std::optional<ON_3dPoint>>(values::Overloaded{
        [&](std::monostate) {
            const ON_Plane free{settings.anchor.value_or(target.origin), target.zaxis};
            return !sphere ? snapped.or_else([&] { return plane(free); }) : plane(free);
        },
        line,
        plane,
        round,
        curved,
        [&](const Geometric& geometry) { return values::borrowed(geometry.shape.get()).and_then([&](const ON_Geometry& shape) { return closest_geometry(shape, sight, snapped); }); },
        [&](Construction_plane) {
            ON_Plane drawn = viewport.ConstructionPlane().m_plane;
            const bool through = settings.sets(rhino_drag_flags_through_base) || (settings.sets(rhino_drag_flags_ortho) && aids.Planar());
            drawn.SetOrigin(through ? settings.base.value_or(drawn.origin) : drawn.origin);
            const bool projected = sphere.has_value() || settings.sets(rhino_drag_flags_projects_snaps) || aids.ProjectOsnaps();
            return projected ? plane(drawn) : snapped.or_else([&] { return plane(drawn); });
        },
        [&](Target_plane) { return plane(target); },
        [&](const Virtual_plane& constraint) {
            ON_Plane construction = viewport.ConstructionPlane().m_plane;
            construction.SetOrigin(constraint.plane.origin);
            ON_Line crossing;
            return ON_Intersect(construction, constraint.plane, crossing) ? line(crossing) : plane(constraint.plane);
        }
    });
    return values::present(point.and_then([](const ON_3dPoint& resolved) static { return resolved.IsValid() ? std::optional{resolved} : std::nullopt; }), values::Rhino_error::declined);
}

}
