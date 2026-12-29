#include "guides.hxx"

#import <AppKit/NSApplication.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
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

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/requirements.hxx"
#include "drags.hxx"
#include "events.hxx"
#include "pointers.hxx"
#include "rhino/boundary.hxx"
#include "rhino/enumerations.hxx"
#include "rhino/errors.hxx"
#include "rhino/geometry.h"
#include "rhino/geometry.hxx"
#include "rhino/guides.h"
#include "rhino/identities.h"
#include "rhino/threads.hxx"
#include "rhino/viewport/displays.hxx"
#include "rhino/widgets/drawing/styles.hxx"
#include "rhino/widgets/lists/display_lists.h"
#include "rhino/widgets/lists/display_lists.hxx"
#include "rhino/widgets/lists/motions.hxx"
#include "rhino/widgets/lists/rows.hxx"
#include "rhino/widgets/lists/scalars.hxx"

using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::decode_optional;
using data::outcomes::filled;
using data::outcomes::One_of;
using data::outcomes::Overloaded;
using data::outcomes::present;
using data::outcomes::require;

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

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

// --- [DECODING]

auto transform_constraint(Constraint constraint, const ON_Xform& outer) -> std::expected<Constraint, values::Rhino_error> {
    const auto move = Overloaded{
        [&outer](One_of<ON_Line, ON_Arc, ON_Circle, ON_Plane, ON_Sphere> auto& shape) { return shape.Transform(outer); },
        [](One_of<std::monostate, Construction_plane, Target_plane> auto&) static { return true; },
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
    return filled(std::move(constraint), values::Rhino_error::invalid, [&](Constraint& held) { return outer.IsIdentity() || held.visit<bool>(move); });
}

auto spanned(const Motion_axes& frame, const ON_3dPoint& point) -> Constraint {
    const std::span<const std::size_t> axes = frame.axes();
    return axes.size() == 1U   ? Constraint{ON_Line{point, point + frame.directions[axes[0]]}}
           : axes.size() == 2U ? Constraint{ON_Plane{point, frame.directions[axes[0]], frame.directions[axes[1]]}}
                               : Constraint{};
}

auto circled(const Motion_axes& frame, const ON_3dPoint& handle) -> Constraint {
    const ON_3dPoint& origin = frame.plane.origin;
    const ON_3dVector& axis = frame.directions[frame.slots[0]];
    const ON_3dPoint center = ON_Line{origin, origin + axis}.ClosestPointTo(handle);
    const double radius = center.DistanceTo(handle);
    return radius > ON_ZERO_TOLERANCE ? Constraint{ON_Circle{ON_Plane{center, axis}, radius}} : Constraint{ON_Plane{origin, axis}};
}

auto constraint_of(const rhino_motion& motion, const Motion_start& start, const ON_3dPoint& handle) -> std::expected<Constraint, values::Rhino_error> {
    return values::visit_enumerator(motion.kind,
        Overloaded{
            [&](One_of<magic_enum::enum_constant<rhino_motion_kind_translate>, magic_enum::enum_constant<rhino_motion_kind_outward>> auto) -> std::expected<Constraint, values::Rhino_error> {
                return spanned(start.frame, handle);
            },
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
                return start.track.transform([](const Track& track) static { return Constraint{Geometric{.shape = track.curve}}; }).value_or(Constraint{});
            }
        });
}

auto freedom_of(const Constraint& constraint) -> Freedom {
    return constraint.visit<Freedom>(Overloaded{
        [](const ON_Line& line) { return Direction{line.Direction()}; },
        [](const ON_Plane& plane) { return Normal{plane.zaxis}; },
        [](const std::derived_from<ON_Circle> auto& circle) { return Normal{circle.plane.zaxis}; },
        [](const Geometric& geometric) {
            ON_Plane flat;
            return borrowed(ON_Curve::Cast(geometric.shape.get()))
                .transform([&flat](const ON_Curve& curve) { return curve.IsPlanar(&flat) ? Freedom{Normal{flat.zaxis}} : Freedom{}; })
                .value_or(Freedom{});
        },
        [](const One_of<std::monostate, ON_Sphere, ON_Cylinder, Construction_plane, Target_plane, Virtual_plane> auto&) { return std::monostate{}; }
    });
}

auto joined(const Freedom& first, const Freedom& second) -> Freedom {
    static constexpr auto spanning = [](const Normal& plane, const Direction& line) static { return line.vector.IsPerpendicularTo(plane.vector) ? Freedom{plane} : Freedom{}; };
    return std::visit<Freedom>(
        Overloaded{
            [](const Direction& left, const Direction& right) { return left.vector.IsParallelTo(right.vector) != 0 ? Freedom{left} : Freedom{Normal{ON_CrossProduct(left.vector, right.vector)}}; },
            spanning,
            [](const Direction& line, const Normal& plane) { return spanning(plane, line); },
            [](const Normal& left, const Normal& right) { return left.vector.IsParallelTo(right.vector) != 0 ? Freedom{left} : Freedom{}; },
            [](std::monostate, const One_of<std::monostate, Direction, Normal> auto&) static { return Freedom{}; },
            [](const One_of<Direction, Normal> auto&, std::monostate) static { return Freedom{}; }
        },
        first,
        second);
}

auto shape_of(std::span<const rhino_motion> motions, std::span<const Motion_start> starts, const ON_3dPoint& handle) -> std::expected<Constraint, values::Rhino_error> {
    const auto shared = [&] {
        const auto freedoms =
            std::views::zip_transform([&handle](const rhino_motion& motion, const Motion_start& start) { return constraint_of(motion, start, handle).transform(freedom_of); }, motions, starts);
        return std::ranges::fold_left_first(freedoms, [](const auto& first, const auto& next) { return build_from(joined, first, next); })
            .value_or(Freedom{})
            .transform([&handle](const Freedom& span) {
                return span.visit<Constraint>(Overloaded{
                    [](std::monostate) { return Constraint{}; },
                    [&handle](const Normal& normal) { return ON_Plane{handle, normal.vector}; },
                    [&handle](const Direction& direction) { return ON_Line{handle, handle + direction.vector}; }
                });
            });
    };
    return motions.size() == 1U ? constraint_of(motions.front(), starts.front(), handle) : shared();
}

}

auto guide_of(const Reader& reader, std::span<const Motion_start> starts, const ON_Xform& motions, const ON_3dPoint& start, std::uint32_t document) -> std::expected<Guide, values::Rhino_error> {
    const Rows& rows = reader.rows();
    const Reader world = reader.in_world();
    const auto points = [&](rhino_range places) { return places_of(world, places) | std::views::transform([&motions](const ON_3dPoint& point) { return motions * point; }); };
    const auto moved = [&](const rhino_drag& drag, const Guide& stated) {
        const auto shape =
            drag.guide.constraint.kind == rhino_constraint_kind_none ? shape_of(slice(rows.motions, drag.motions), starts, start) : std::expected<Constraint, values::Rhino_error>{stated.constraint};
        const auto constraint = shape.and_then([&motions](const Constraint& held) { return transform_constraint(held, motions); });
        const auto drawn = decode_optional(stated.draw_bounds,
            [&motions](const ON_BoundingBox& bounds) { return filled(bounds, values::Rhino_error::invalid, [&motions](ON_BoundingBox& held) { return held.Transform(motions); }); });
        return build_from(
            [&](Constraint carried, std::optional<ON_BoundingBox> bounds) {
                const auto base = points(drag.base);
                return Guide{
                    .constraint = std::move(carried),
                    .base = base.empty() ? std::nullopt : std::optional{base.front()},
                    .base_object = stated.base_object,
                    .distance = drag.distance.count == 0U ? std::nullopt : std::optional{evaluate(world, rows.scalars[drag.distance.first])},
                    .excluded = stated.excluded,
                    .draw_bounds = bounds,
                    .snap_points = points(drag.snap_points) | std::ranges::to<std::vector>(),
                    .construction_points = points(drag.construction_points) | std::ranges::to<std::vector>(),
                    .previews = slice(rows.objects, drag.previews)
                                | std::views::transform([document](const ON_UUID& id) { return borrowed(CRhinoObject::FromId(document, id)); })
                                | std::views::join
                                | std::views::transform([](const CRhinoObject& object) { return CRhinoObjRef{&object}; })
                                | std::ranges::to<std::vector>(),
                    .flags = stated.flags,
                    .drag_flags = drag.flags,
                    .elevator = stated.elevator
                };
            },
            constraint,
            drawn);
    };
    return drag_of(rows, reader.part())
        .transform([&](const rhino_drag& drag) {
            const auto geometry = [&] {
                return std::expected<std::shared_ptr<const ON_Geometry>, values::Rhino_error>{rows.geometries[drag.guide.constraint.data.geometry].visit<std::shared_ptr<const ON_Geometry>>(
                    [](const auto& held) { return held; })};
            };
            return guide_of(drag.guide, geometry).and_then([&](const Guide& stated) { return moved(drag, stated); });
        })
        .value_or(Guide{});
}

auto snap_tracks_of(const Reader& reader, const ON_Xform& motions) -> std::vector<Snap_track> {
    const Rows& rows = reader.rows();
    const auto placed = [&, world = reader.in_world()](const rhino_snap_curve& row) {
        return track_of(world, row.track).and_then([&](const Track& track) {
            Snap_track held{.row = row, .track = track};
            held.form = track.curve->GetNurbForm(held.placed);
            const bool moved = held.form != 0 && held.placed.ChangeDimension(3) && held.placed.Transform(motions);
            return moved ? std::optional{std::move(held)} : std::nullopt;
        });
    };
    return drag_slice(rows, reader.part(), rows.snap_curves, &rhino_drag::snap_curves) | std::views::transform(placed) | std::views::join | std::views::as_rvalue | std::ranges::to<std::vector>();
}

// --- [GETTERS]

Snap_exclusions::Snap_exclusions(const Guide& guide) {
    const auto named = std::views::filter([](const CRhinoObjRef& object) { return object.ObjectUuid() != ON_nil_uuid; });
    std::ranges::for_each(std::views::concat(std::ranges::ref_view{guide.excluded}, guide.previews) | named,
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

auto apply_constraint(const Guide& guide, CRhinoGetPoint& getter) -> std::expected<void, values::Rhino_error> {
    const bool off = guide.sets(rhino_guide_flags_off_object);
    return guide.constraint.visit<std::expected<void, values::Rhino_error>>(Overloaded{
        [](std::monostate) { return std::expected<void, values::Rhino_error>{}; },
        [&getter]<typename Shape>(const Shape& shape) { return require(getter.Constrain(shape), values::Rhino_error::declined); },
        [&getter, &guide](const ON_Plane& plane) { return require(getter.Constrain(plane, guide.elevator != 0), values::Rhino_error::declined); },
        [&](const Geometric& geometric) {
            const ON_Geometry& geometry = *geometric.shape;
            const bool offset = std::fabs(geometric.offset) > 0.0;
            const bool has_face = geometric.face >= 0;
            const bool has_isocurves = geometric.wire_density >= 0;
            const auto plain = [&](const auto& held) {
                return require(!offset && !has_face && !has_isocurves, values::Rhino_error::unsupported).and_then([&] { return require(getter.Constrain(held, off), values::Rhino_error::declined); });
            };
            const auto with_offset = [&](const auto& held) {
                return require(!has_face && !has_isocurves, values::Rhino_error::unsupported).and_then([&] {
                    return require(offset ? getter.ConstrainEx(held, off, geometric.offset) : getter.Constrain(held, off), values::Rhino_error::declined);
                });
            };
            const auto face = [&](const ON_BrepFace& held) {
                return require(!offset && !has_face, values::Rhino_error::unsupported).and_then([&] {
                    return require(getter.Constrain(held, geometric.wire_density, off), values::Rhino_error::declined);
                });
            };
            const auto brep = [&](const ON_Brep& held) {
                return require(!offset, values::Rhino_error::unsupported).and_then([&] { return require(geometric.face < held.m_F.Count(), values::Rhino_error::out_of_range); }).and_then([&] {
                    return require(getter.Constrain(held, geometric.wire_density, geometric.face, off), values::Rhino_error::declined);
                });
            };
            return borrowed(ON_Curve::Cast(&geometry))
                .transform(plain)
                .or_else([&] { return borrowed(ON_BrepFace::Cast(&geometry)).transform(face); })
                .or_else([&] { return borrowed(ON_Surface::Cast(&geometry)).transform(plain); })
                .or_else([&] { return borrowed(ON_Brep::Cast(&geometry)).transform(brep); })
                .or_else([&] { return borrowed(ON_Mesh::Cast(&geometry)).transform(with_offset); })
                .or_else([&] { return borrowed(ON_SubD::Cast(&geometry)).transform(with_offset); })
                .value_or(std::unexpected{values::Rhino_error::mismatched});
        },
        [&](Construction_plane) {
            return require(getter.ConstrainToConstructionPlane(guide.sets(rhino_guide_flags_through_base), guide.sets(rhino_guide_flags_projects_snaps)), values::Rhino_error::declined);
        },
        [&getter](Target_plane) { return require(getter.ConstrainToTargetPlane(), values::Rhino_error::declined); },
        [&getter](const Virtual_plane& plane) { return require(getter.ConstrainToVirtualCPlaneIntersection(plane.plane), values::Rhino_error::declined); }
    });
}

auto previewed(const Guide& guide [[clang::lifetimebound]]) {
    return guide.previews | std::views::transform([](const CRhinoObjRef& preview) { return borrowed(preview.Object()); }) | std::views::join;
}

auto point_aids(const Guide& guide, CRhinoGetPoint& getter) -> void {
    std::ranges::for_each(guide.base_object, [&](const CRhinoObjRef& object) { getter.SetBaseObjRef(object); });
    const auto prohibited = guide.excluded.and_then([](const CRhinoObjRef& object) { return borrowed(object.Object()); }).or_else([&guide] {
        auto previews = previewed(guide);
        return borrowed(previews.begin(), previews.end());
    });
    getter.ProhibitObjectSnap(prohibited ? &*prohibited : nullptr);
    std::ranges::for_each(guide.draw_bounds, [&](const ON_BoundingBox& bounds) { getter.SetDynamicDrawBounds(bounds); });
    getter.SetDrawsShadedMeshes(guide.sets(rhino_guide_flags_shaded_meshes));
    getter.PermitElevatorMode(guide.elevator);
}

auto permits(const Guide& guide, CRhinoGetPoint& getter) -> void {
    const auto permit = [&guide](rhino_drag_flags bit) -> BOOL32 { return guide.sets(bit) ? TRUE : FALSE; };
    std::ranges::for_each(guide.distance, [&](double distance) { getter.ConstrainDistanceFromBasePoint(distance); });
    getter.AddSnapPoints(static_cast<int>(guide.snap_points.size()), guide.snap_points.data());
    std::ranges::for_each(guide.construction_points, [&](const ON_3dPoint& point) { getter.AddConstructionPoint(point); });
    getter.PermitObjectSnap(permit(rhino_drag_flags_object_snap));
    getter.PermitOrthoSnap(permit(rhino_drag_flags_ortho));
    auto tracking = std::ranges::ref_view{guide.base} | std::views::filter([&guide](const ON_3dPoint&) { return guide.sets(rhino_drag_flags_tracking_line); });
    std::ranges::for_each(tracking, [&getter](const ON_3dPoint& base) { getter.DrawLineFromPoint(base, TRUE); });
    getter.PermitFromOption(permit(rhino_drag_flags_from));
    getter.PermitTabMode(guide.sets(rhino_drag_flags_tab));
    const auto curve_marks = permit(rhino_drag_flags_curve_marks);
    getter.EnableCurveSnapTangentBar(curve_marks);
    getter.EnableCurveSnapPerpBar(curve_marks);
    getter.EnableCurveSnapArrow(curve_marks);
}

auto add_previews(const Guide& guide, CRhinoXformObjectList& previews) -> void {
    const auto whole = [](const CRhinoObjRef& preview) static { return preview.GeometryComponentIndex() == ON_COMPONENT_INDEX::UnsetComponentIndex; };
    std::ranges::for_each(guide.previews | std::views::filter(whole), [&](const CRhinoObjRef& preview) { previews.AddObject(preview, true); });
}

}

auto aid(const Guide& guide, CRhinoGetPoint& getter) -> std::expected<void, values::Rhino_error> {
    return apply_constraint(guide, getter).transform([&] { point_aids(guide, getter); });
}

auto apply(const Guide& guide, CRhinoGetPoint& getter) -> std::expected<void, values::Rhino_error> {
    std::ranges::for_each(guide.base, [&](const ON_3dPoint& base) { getter.SetBasePoint(base, true); });
    return aid(guide, getter).transform([&] { permits(guide, getter); });
}

Defined_drag::Defined_drag(Subject& subject)
    : subject_{subject} {
    AcceptNumber(true);
    ConstrainDistanceFromBasePoint(0.0);
    const Guide defaults{};
    point_aids(defaults, *this);
    permits(defaults, *this);
    SetCommandPrompt(subject.prompt());
}

auto Defined_drag::configure(const Guide& guide) -> std::expected<void, values::Rhino_error> {
    return apply(guide, *this).transform([&] {
        exclusions_ = Snap_exclusions{guide};
        CRhinoXformObjectList previews;
        add_previews(guide, previews);
        AppendObjects(previews);
    });
}

// --- [DIRECT_INPUT]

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
    const auto curve = borrowed(ON_Curve::Cast(&geometry));
    const auto brep = borrowed(ON_Brep::Cast(&geometry));
    const auto nearest = [&](const ON_3dPoint& point) {
        ON_2dPoint uv{};
        ON_3dPoint projected;
        return curve.and_then([&](const ON_Curve& path) { return path.GetClosestPoint(point, &uv.x) ? std::optional{path.PointAt(uv.x)} : std::nullopt; })
            .or_else(
                [&] { return brep.and_then([&](const ON_Brep& solid) { return RhinoBrepClosestPoint(solid, point, nullptr, &uv.x, &uv.y, &projected) ? std::optional{projected} : std::nullopt; }); })
            .or_else([&] {
                return borrowed(ON_Surface::Cast(&geometry)).and_then([&](const ON_Surface& surface) {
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
            return borrowed(ON_Curve::Cast(selected))
                .transform([&](const ON_Curve& edge) { return edge.PointAt(uv.x); })
                .or_else([&] { return borrowed(ON_Surface::Cast(selected)).transform([&](const ON_Surface& face) { return face.PointAt(uv.x, uv.y); }); })
                .or_else([&] { return borrowed(ON_Point::Cast(selected)).transform([](const ON_Point& point) static { return point.point; }); });
        };
        return ON_LineCurve{sight}.GetNurbForm(path) != 0 && RhinoGetClosestPoint(path, ray_parameter, shapes, index, component, uv.x, uv.y) ? placed() : std::nullopt;
    };
    return snapped ? nearest(*snapped) : toward_ray();
}

auto direct_constraint(const Guide& guide) -> std::expected<void, values::Rhino_error> {
    const bool fixed_distance = guide.fixed_distance().has_value();
    const bool supported = guide.constraint.visit(Overloaded{
        [&guide, fixed_distance](const Geometric& geometry) {
            return geometry.shape
                   && (ON_Curve::Cast(geometry.shape.get()) != nullptr
                       || (guide.sets(rhino_guide_flags_off_object) && (ON_Brep::Cast(geometry.shape.get()) != nullptr || ON_Surface::Cast(geometry.shape.get()) != nullptr)))
                   && !fixed_distance && !std::islessgreater(geometry.offset, 0.0) && geometry.face < 0 && geometry.wire_density < 0;
        },
        [fixed_distance](const One_of<ON_Arc, ON_Circle, ON_Sphere, ON_Cylinder> auto&) { return !fixed_distance; },
        [](const One_of<std::monostate, ON_Line, ON_Plane, Construction_plane, Target_plane, Virtual_plane> auto&) static { return true; }
    });
    return require(supported, values::Rhino_error::unsupported);
}

auto projected_point(const Guide& guide, const CRhinoViewport& viewport, const ON_Line& sight, std::optional<ON_3dPoint> snapped) -> std::expected<ON_3dPoint, values::Rhino_error> {
    const CRhinoAppSettings& aids = RhinoApp().AppSettings();
    const auto sphere = guide.fixed_distance().transform([&guide](double distance) { return ON_Sphere{*guide.base, distance}; });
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
    const auto curved = [&](const One_of<ON_Sphere, ON_Cylinder> auto& shape) -> std::optional<ON_3dPoint> {
        std::array<ON_3dPoint, 2> hits{};
        const int count = ON_Intersect(sight, shape, hits[0], hits[1]);
        return snapped      ? std::optional{shape.ClosestPointTo(*snapped)}
               : count == 0 ? near_of(sight, std::span{hits}.last(1U), {})
               : count == 3 ? std::optional{sight.ClosestPointTo(guide.anchor.value_or(sight.from))}
                            : near_of(sight, std::span{hits}.first(static_cast<std::size_t>(count)), guide.anchor);
    };
    const auto line = [&](const ON_Line& constraint) -> std::optional<ON_3dPoint> {
        return closest(constraint).and_then([&](const ON_3dPoint& point) {
            const auto limited = [&](const ON_Sphere& reach) {
                std::array<ON_3dPoint, 2> hits{};
                const int count = ON_Intersect(constraint, reach, hits[0], hits[1]);
                return near_of(sight, std::span{hits}.first(static_cast<std::size_t>(count)), point);
            };
            return sphere.transform(limited).value_or(std::optional{point});
        });
    };
    const auto plane = [&](const ON_Plane& constraint) -> std::optional<ON_3dPoint> {
        const auto ortho = [&](const ON_3dPoint& point) {
            const auto base = constraint.ClosestPointTo(*guide.base);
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
        const bool orthogonal = guide.base && guide.sets(rhino_drag_flags_ortho) && aids.Ortho();
        const auto point = [&] { return pierce(sight, constraint).transform([&](const ON_3dPoint& hit) { return orthogonal ? ortho(hit) : hit; }); };
        return sphere ? limited() : snapped.transform([&constraint](const ON_3dPoint& snap) { return constraint.ClosestPointTo(snap); }).or_else(point);
    };
    const ON_Viewport& view = viewport.VP();
    const ON_Plane target{view.TargetPoint(), view.CameraZ()};
    const auto point = guide.constraint.visit<std::optional<ON_3dPoint>>(Overloaded{
        [&](std::monostate) {
            const ON_Plane free{guide.anchor.value_or(target.origin), target.zaxis};
            return !sphere ? snapped.or_else([&] { return plane(free); }) : plane(free);
        },
        line,
        plane,
        round,
        curved,
        [&](const Geometric& geometry) { return borrowed(geometry.shape.get()).and_then([&](const ON_Geometry& shape) { return closest_geometry(shape, sight, snapped); }); },
        [&](Construction_plane) {
            ON_Plane drawn = viewport.ConstructionPlane().m_plane;
            const bool through = guide.sets(rhino_guide_flags_through_base) || (guide.sets(rhino_drag_flags_ortho) && aids.Planar());
            drawn.SetOrigin(through ? guide.base.value_or(drawn.origin) : drawn.origin);
            const bool projected = sphere.has_value() || guide.sets(rhino_guide_flags_projects_snaps) || aids.ProjectOsnaps();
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
    return present(point.and_then([](const ON_3dPoint& resolved) static { return resolved.IsValid() ? std::optional{resolved} : std::nullopt; }), values::Rhino_error::declined);
}

auto snap_near(const Guide& guide, const Snap_exclusions& exclusions, CRhinoViewport& viewport, const ON_Line& sight, ON_2dPoint screen) -> std::optional<Snap_mark> {
    const auto& aids = RhinoApp().AppSettings();
    const bool objects = guide.sets(rhino_drag_flags_object_snap) && aids.EnableOsnaps();
    const auto native = [&] -> std::optional<Snap_mark> {
        CRhinoView* const view = viewport.ParentView();
        const ON_3dPoint probe = sight.ClosestPointTo(guide.anchor.value_or(viewport.VP().TargetPoint()));
        ON_3dPoint resolved;
        CRhinoSnapEvent snap;
        return view != nullptr && &view->ActiveViewport() == &viewport && probe.IsValid() && RhinoGetSnapPoint(*view, probe, resolved, &snap) && exclusions.allows(snap) ? Snap_mark::of(snap)
                                                                                                                                                                         : std::nullopt;
    };
    const auto authored = [&] -> std::optional<Snap_mark> {
        ON_Xform projection;
        const auto marks = [](std::span<const ON_3dPoint> points, rhino_display_snap_source source) {
            return points | std::views::transform([source](const ON_3dPoint& point) { return Snap_mark{.point = point, .mode = CRhinoAppSettings::os_point, .source = source}; });
        };
        const auto added = objects && aids.OsnapMode(CRhinoAppSettings::os_point) ? std::span{guide.snap_points} : std::span<const ON_3dPoint>{};
        const auto candidates = std::views::concat(marks(guide.construction_points, rhino_display_snap_source_construction_point), marks(added, rhino_display_snap_source_added_point));
        const double aperture = RhinoOsnapPickboxRadius() * dpi_at(viewport).value_or(1.0);
        const auto distance = [&](const Snap_mark& candidate) {
            double along{};
            return sight.ClosestPointTo(candidate.point, &along) && along >= 0.0 ? screen.DistanceTo(ON_2dPoint{projection * candidate.point}) : std::numeric_limits<double>::infinity();
        };
        const auto nearest = [&] {
            const auto found = std::ranges::min_element(candidates, {}, distance);
            return found != candidates.end() && distance(*found) <= aperture ? std::optional{*found} : std::nullopt;
        };
        return !candidates.empty() && viewport.VP().GetXform(ON::world_cs, ON::screen_cs, projection) ? nearest() : std::nullopt;
    };
    return authored().or_else([&] { return objects ? native() : std::nullopt; });
}

// --- [DRAGGING]

auto owns_input(const std::shared_ptr<Authority>& authority) -> bool { return authority == nullptr || authority->active(); }

auto owns_input(const Subject& subject) -> bool { return owns_input(subject.authority()); }

auto attach(std::optional<boost::scope::scope_exit<Unbind_getter>>& binding, const std::shared_ptr<Authority>& authority, CRhinoGet& getter) -> void {
    const auto bind = [&] {
        binding.emplace(bind_getter(authority, getter));
        return std::optional<Authority&>{*authority};
    };
    const auto bound = authority && !binding ? bind() : std::nullopt;
    std::ranges::for_each(bound, &Authority::announce);
}

auto valid_movement(const std::optional<Movement>& moved) -> bool {
    return !moved || (moved->xform.IsValid() && (!moved->grip_scales || std::ranges::all_of(*moved->grip_scales, [](double scale) static { return ON_IsValid(scale); })));
}

}

auto Pane::show() const -> void {
    distance ? RhinoApp().SetStatusBarDistancePane(value) : RhinoApp().SetStatusBarNumberPane(value);
    drawn ? RhinoApp().SetCursorToolTipPane(CRhinoApp::number_pane, ON_wString::EmptyString) : RhinoApp().SetCursorToolTipNumberPane(value, distance);
}

Subject::~Subject() = default;

auto Defined_drag::run(Subject& subject, std::uint32_t document, std::optional<const Guide&> pressed) -> std::expected<Drag_result, values::Rhino_error> {
    Defined_drag getter{subject};
    getter.SetDocument(document);
    getter.AcceptNothing(pressed ? FALSE : TRUE);
    getter.event_viewport_ = pressed.transform(&Guide::viewport).value_or(0U);
    return pressed.transform([&getter](const Guide& guide) { return getter.configure(guide); }).value_or(std::expected<void, values::Rhino_error>{}).and_then([&getter] { return getter.get(); });
}

constinit thread_local const Defined_drag* Defined_drag::active{};

auto Defined_drag::elevator_of(const CRhinoGetPoint& getter) -> std::optional<ON_Line> {
    ON_Line line;
    return active == &getter && active->InElevatorMode(line) && line.IsValid() ? std::optional{line} : std::nullopt;
}

auto Defined_drag::get() -> std::expected<Drag_result, values::Rhino_error> {
    const values::Protected_region region;
    const boost::scope::scope_exit restore{[prior = std::exchange(active, this), this] noexcept {
        binding_.reset();
        active = prior;
    }};
    const auto authority = subject_.authority();
    const auto owned = [&authority] { return require(owns_input(authority), values::Rhino_error::declined); };
    const auto ask = [&] {
        const bool feedback = ObjectList().DisplayFeedbackEnabled();
        show_feedback(true);
        const boost::scope::scope_exit stopped{[this, feedback] noexcept {
            values::contain([&] { show_feedback(feedback); });
            values::contain([&] { ResetGrips(false); });
        }};
        const CRhinoGet::result result = GetPoint(nullptr, true);
        const auto capture = subject_.authority();
        const bool retained = capture == nullptr || (capture->active() && result != CRhinoGet::timeout);
        return require(retained, values::Rhino_error::declined).and_then([&] {
            const auto pose = [](const Movement& movement) static { return movement.xform; };
            Drag_result ended{
                .result = result,
                .command = CommandResult(),
                .number = result == CRhinoGet::number ? std::optional{Number()} : std::nullopt,
                .view = borrowed(View()),
                .last_transform = accepted_.transform(pose),
                .viewport = event_viewport_
            };
            const auto finish = [&] {
                const ON_2iPoint window = Point2d();
                const auto view = viewport::viewport_of(event_viewport_).and_then([&](CRhinoViewport& sampled) {
                    const bool serves = ended.view.transform([&sampled](CRhinoView& parent) { return sampled.ParentView() == &parent; }).value_or(window == ON_2iPoint::Unset);
                    return serves ? std::optional<CRhinoViewport&>{sampled} : std::nullopt;
                });
                return present(view, values::Rhino_error::declined).and_then([&](CRhinoViewport& receiving) {
                    return sample(receiving, Point(), window, Clock::now()).and_then([&](Sampled final) {
                        const auto equivalent = [&] {
                            Pointer input = final.pointer;
                            input.pressure = input.pressure.or_else([&] { return sampled_->pointer.pressure; });
                            return sampled_->pointer.same_input(input);
                        };
                        const bool cached = sampled_ && sampled_->viewport == final.viewport && equivalent();
                        return resolve(receiving, cached ? *sampled_ : final).transform([&](const std::optional<Movement>& motion) {
                            ended.transform = motion.transform(pose);
                            ended.last_transform = accepted_.transform(pose);
                            return ended;
                        });
                    });
                });
            };
            return result == CRhinoGet::point ? values::contain(std::unexpected{values::Rhino_error::failed}, finish) : std::expected<Drag_result, values::Rhino_error>{ended};
        });
    };
    return owned()
        .and_then([&] {
            attach(binding_, authority, *this);
            return owned();
        })
        .and_then(ask);
}

auto Defined_drag::sample(const CRhinoViewport& viewport, const ON_3dPoint& point, std::optional<const ON_2iPoint&> window, Clock::time_point now) const
    -> std::expected<Sampled, values::Rhino_error> {
    const unsigned int serial = viewport.RuntimeSerialNumber();
    return require(exclusions_.allows(SnapEvent()), values::Rhino_error::declined)
        .and_then([&] -> std::expected<Pointer, values::Rhino_error> {
            const bool unmoved = window && *window == ON_2iPoint::Unset && sampled_ && sampled_->viewport == serial && sampled_->pointer.point == point;
            const auto resampled = [&](const Pointer& prior) -> std::expected<Pointer, values::Rhino_error> {
                return pointer_from(prior.screen, point, prior.ray, *this, NSApp.currentEvent, now, prior.device, prior.dpi);
            };
            return unmoved ? resampled(sampled_->pointer) : pointer_at(viewport, point, *this, now, window);
        })
        .transform([serial](Pointer taken) { return Sampled{.pointer = std::move(taken), .viewport = serial}; });
}

auto Defined_drag::resolve(CRhinoViewport& viewport, Sampled& sample) -> const std::expected<std::optional<Movement>, values::Rhino_error>& {
    const auto solve = [&] {
        resolving_ = true;
        const auto restore = boost::scope::make_scope_exit([this] noexcept { resolving_ = false; });
        return require(owns_input(subject_), values::Rhino_error::declined)
            .and_then([&] { return values::contain(std::unexpected{values::Rhino_error::failed}, [&] { return subject_.on_move(viewport, sample.pointer); }); })
            .and_then([&](std::optional<Movement> moved) {
                const bool valid = owns_input(subject_) && valid_movement(moved);
                return require(valid, values::Rhino_error::declined).transform([&] {
                    accepted_ = moved.or_else([this] { return accepted_; });
                    return moved;
                });
            });
    };
    return sample.motion ? *sample.motion : sample.motion.emplace(solve());
}

auto Defined_drag::CalculateTransform(CRhinoViewport& viewport, const ON_3dPoint& point, ON_Xform& xform) -> BOOL32 {
    const bool matches = !resolving_ && sampled_ && sampled_->viewport == viewport.RuntimeSerialNumber() && sampled_->pointer.point == point;
    const auto moved = borrowed(matches ? &*sampled_ : nullptr)
                           .transform([&](Sampled& sample) {
                               const auto& motion = resolve(viewport, sample);
                               return motion ? std::optional<const Movement&>{*motion} : std::optional<const Movement&>{accepted_};
                           })
                           .value_or(std::optional<const Movement&>{accepted_});
    const std::optional<const Movement&> applied = owns_input(subject_) ? moved : std::nullopt;
    std::ranges::for_each(applied, [&](const Movement& movement) {
        xform = movement.xform;
        const auto [x, y, z] = movement.grip_scales.value_or(std::array{ON_UNSET_VALUE, ON_UNSET_VALUE, ON_UNSET_VALUE});
        SetGripFrameTransform(x, y, z);
    });
    return applied ? TRUE : FALSE;
}

auto Defined_drag::OnMouseDown(CRhinoViewport& viewport, UINT, const ON_3dPoint& point, const ON_2iPoint* window) -> void {
    const auto press = [&] {
        resolving_ = true;
        const auto restore = boost::scope::make_scope_exit([this] noexcept { resolving_ = false; });
        event_viewport_ = viewport.RuntimeSerialNumber();
        accepted_.reset();
        sampled_ = sample(viewport, point, borrowed(window), Clock::now());
        return sampled_.transform([&](const Sampled& pressed) {
            subject_.on_press(*this, viewport, pressed.pointer);
            attach(binding_, subject_.authority(), *this);
            show_feedback(owns_input(subject_));
        });
    };
    values::contain([&] { return require(!resolving_ && owns_input(subject_), values::Rhino_error::declined).and_then(press); });
}

auto Defined_drag::OnMouseMove(CRhinoViewport& viewport, UINT flags, const ON_3dPoint& point, const ON_2iPoint* window) -> void {
    const auto move = [&] {
        event_viewport_ = viewport.RuntimeSerialNumber();
        sampled_ = sample(viewport, point, borrowed(window), Clock::now()).transform([this](const Sampled& next) {
            const bool repeated = sampled_ && sampled_->viewport == next.viewport && sampled_->pointer.same_input(next.pointer);
            return Sampled{.pointer = next.pointer, .viewport = next.viewport, .motion = repeated ? sampled_->motion : std::nullopt};
        });
        CRhinoGetXform::OnMouseMove(viewport, flags, point, window);
        return require(owns_input(subject_), values::Rhino_error::declined);
    };
    values::contain(
        [&] { return require(!resolving_ && owns_input(subject_), values::Rhino_error::declined).and_then(move).transform([this] { std::ranges::for_each(subject_.pane(), &Pane::show); }); });
}

auto Defined_drag::DynamicDraw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& point) -> void {
    const Clock::time_point now = Clock::now();
    values::contain([&] {
        return require(owns_input(subject_), values::Rhino_error::declined)
            .and_then([&] {
                subject_.on_draw(pipeline, point, now);
                return require(owns_input(subject_), values::Rhino_error::declined);
            })
            .transform([&] { CRhinoGetXform::DynamicDraw(pipeline, point); });
    });
}

// --- [RESOLVING]

Resolver::Resolver(const Guide& guide, std::uint32_t document)
    : exclusions_{guide}, guide_{guide}, document_{document} {
    configured_ = (guide.sets(rhino_drag_flags_scrub) ? std::expected<void, values::Rhino_error>{} : direct_constraint(guide)).transform([&] {
        add_previews(guide, previews_);
        previews_.EnableDisplayFeedback(true);
    });
}

Resolver::~Resolver() { previews_.EnableDisplayFeedback(false); }

auto Resolver::at(const CRhinoMouseEventArgs& mouse, ON_2dVector offset, Clock::time_point now) -> std::expected<Pointer, values::Rhino_error> {
    return configured_.and_then([&] { return present(mouse.Viewport(), values::Rhino_error::missing); }).and_then([&](CRhinoViewport& viewport) {
        return require(viewport.DocumentRuntimeSerialNumber() == document_, values::Rhino_error::mismatched).and_then([&] {
            const ON_2dPoint screen = ON_2dPoint{mouse.MousePositionDP()} + offset;
            const ON_Line event_ray = mouse.MouseFrustumLine();
            const auto ray = offset.IsZero() && event_ray.IsValid() ? std::optional{event_ray} : ray_at(viewport, screen);
            return present(ray, values::Rhino_error::declined).and_then([&](const ON_Line& sight) {
                const auto snap = snap_near(guide_, exclusions_, viewport, sight, screen);
                return projected_point(guide_, viewport, sight, snap.transform(&Snap_mark::point)).transform([&](const ON_3dPoint& world) {
                    Pointer pointer = pointer_from(screen, world, sight, std::nullopt, NSApp.currentEvent, now, ON_2dPoint{mouse.MousePositionDP()}, mouse.DpiScale());
                    pointer.snap = snap;
                    return pointer;
                });
            });
        });
    });
}

auto Resolver::preview(const ON_Xform& xform) -> void { previews_.UpdateDisplayFeedbackXform(xform); }

}
