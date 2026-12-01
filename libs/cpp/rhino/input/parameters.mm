#include "rhino/input/parameters.hpp"

#import <AppKit/NSEvent.h>
#import <AppKit/NSHapticFeedback.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/display/drawing.h"
#include "rhino/display/drawing.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::input {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::size_t coordinates = 3U;

constexpr std::uint32_t axis_masks = 1U << coordinates;

constexpr std::array<std::array<GUMBALL_MODE, axis_masks>, 3> gumball_modes{
    {
        {gb_mode_nothing, gb_mode_translatex, gb_mode_translatey, gb_mode_translatexy, gb_mode_translatez, gb_mode_translatezx, gb_mode_translateyz, gb_mode_translatefree},
        {gb_mode_nothing, gb_mode_rotatex, gb_mode_rotatey, gb_mode_nothing, gb_mode_rotatez, gb_mode_nothing, gb_mode_nothing, gb_mode_nothing},
        {gb_mode_nothing, gb_mode_scalex, gb_mode_scaley, gb_mode_scalexy, gb_mode_scalez, gb_mode_scalezx, gb_mode_scaleyz, gb_mode_nothing},
    },
};

static_assert(gumball_modes[RasmRhinoMotionKindRotate][4] == gb_mode_rotatez && gumball_modes[RasmRhinoMotionKindScale][3] == gb_mode_scalexy);

// --- [MODELS] --------------------------------------------------------------------------

struct Sample {
    ON_3dPoint pointer;
    ON_3dPoint start;
    std::optional<ON_3dPoint> base;
    ON_Line ray;
    std::optional<std::array<ON_3dVector, 2>> trackball;
};

struct Carry {
    ON_Xform pointer;
    ON_Xform start;
};

struct Freedom {
    std::vector<ON_3dVector> normals;
    std::vector<ON_3dVector> directions;
    bool open;
};

struct Magnet {
    double value;
    ON_wString name;
};

struct Settlement {
    std::vector<double> values;
    std::optional<Capture> capture;
    bool clamped;
};

struct SolveContext {
    std::reference_wrapper<const display::List> list;
    std::reference_wrapper<display::Evaluation> evaluation;
    std::reference_wrapper<const RasmRhinoMotion> motion;
    std::span<const double> initial;
    std::span<const double> current;
    ON_Plane plane;
    std::array<ON_3dVector, coordinates> directions;
    std::vector<std::size_t> axes;
    ON_3dPoint pointer;
    ON_3dPoint start;
    std::uint32_t part;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ROWS]

auto drag_of(const display::Rows& rows [[clang::lifetimebound]], std::optional<std::uint32_t> part) -> std::optional<const RasmRhinoDrag&> {
    return part.and_then([&rows](std::uint32_t index) {
        const RasmRhinoInput& input = rows.parts[index].input;
        return input.kind == RasmRhinoInputKindHold ? std::optional<const RasmRhinoDrag&>{rows.drags[input.drag]} : std::nullopt;
    });
}

auto motions_of(const display::Rows& rows [[clang::lifetimebound]], std::optional<std::uint32_t> part) -> std::span<const RasmRhinoMotion> {
    return drag_of(rows, part).transform([&rows](const RasmRhinoDrag& drag) { return display::slice(rows.motions, drag.motions); }).value_or(std::span<const RasmRhinoMotion>{});
}

auto order_of(const display::Rows& rows, std::optional<std::uint32_t> part) -> std::vector<std::uint32_t> {
    return motions_of(rows, part) | std::views::transform([](const RasmRhinoMotion& motion) { return display::indices_of(motion.components); }) | std::views::join | std::ranges::to<std::vector>();
}

auto writes_of(const display::Rows& rows, std::uint32_t part) -> std::vector<std::uint32_t> {
    std::vector<std::uint32_t> written = rows.writes[part];
    written.append_range(display::indices_of(rows.parts[part].step) | std::views::filter([&rows, part](std::uint32_t step) { return !std::ranges::binary_search(rows.writes[part], step); }));
    std::ranges::sort(written);
    return written;
}

auto is_locked(const display::Rows& rows, std::uint32_t component) -> bool { return has_flag(rows.components[component].flags, RasmRhinoComponentFlagBitsLocked); }

auto values_of(const display::List& list, double display::Value::* field) -> std::vector<double> { return list.values | std::views::transform(field) | std::ranges::to<std::vector>(); }

auto run_of(std::span<const double> values, const RasmRhinoMotion& motion) -> std::span<const double> { return values.subspan(motion.components.first, motion.components.count); }

auto points_of(const display::List& list, display::Evaluation& evaluation, std::uint32_t part, RasmRhinoRange places, const ON_Xform& outer) -> std::vector<ON_3dPoint> {
    const ON_3dPointArray placed = display::places_of(list, evaluation, part, places, display::Source::Current);
    return elements_of(placed.Array(), static_cast<std::size_t>(std::max(placed.Count(), 0)))
        .transform([&outer](std::span<const ON_3dPoint> held) { return held | std::views::transform([&outer](const ON_3dPoint& point) { return outer * point; }) | std::ranges::to<std::vector>(); })
        .value_or(std::vector<ON_3dPoint>{});
}

// --- [MAPS]

auto directions_of(const ON_Plane& plane) -> std::array<ON_3dVector, coordinates> { return {plane.xaxis, plane.yaxis, plane.zaxis}; }

auto axes_of(std::uint32_t mask) -> std::vector<std::size_t> {
    return std::views::iota(0UZ, coordinates) | std::views::filter([mask](std::size_t axis) { return (mask & (1U << axis)) != 0U; }) | std::ranges::to<std::vector>();
}

auto plane_from(std::span<const double> values) -> ON_Plane {
    return ON_Plane{ON_3dPoint{values[0], values[1], values[2]}, ON_3dVector{values[3], values[4], values[5]}, ON_3dVector{values[6], values[7], values[8]}};
}

auto range_of(const RasmRhinoComponent& component) -> ON_Interval { return ON_Interval{component.range.t0, component.range.t1}; }

auto logarithmic(const RasmRhinoComponent& component) -> bool { return has_flag(component.flags, RasmRhinoComponentFlagBitsLogarithmic); }

auto scaled_range_of(const RasmRhinoComponent& component) -> ON_Interval {
    const ON_Interval range = range_of(component);
    return logarithmic(component) ? ON_Interval{std::log(range[0]), std::log(range[1])} : range;
}

auto value_at(const RasmRhinoComponent& component, double fraction) -> double {
    const double scaled = scaled_range_of(component).ParameterAt(fraction);
    return logarithmic(component) ? std::exp(scaled) : scaled;
}

auto ascending(ON_Interval interval) -> ON_Interval { return ON_Interval{interval.Min(), interval.Max()}; }

auto unmap(const display::List& list, display::Evaluation& evaluation, std::uint32_t part, const RasmRhinoMotion& motion, std::size_t index, double placed, double current) -> double {
    const std::span<const RasmRhinoScalar> spans = display::slice(list.rows.scalars, motion.spans);
    if (spans.size() < (2U * index) + 2U) {
        return placed;
    }
    const RasmRhinoComponent& component = list.rows.components[motion.components.first + index];
    const ON_Interval reach{display::evaluate(list, evaluation, part, spans[2U * index]), display::evaluate(list, evaluation, part, spans[(2U * index) + 1U])};
    return std::isnormal(reach.Length()) && std::isnormal(scaled_range_of(component).Length()) ? value_at(component, reach.NormalizedParameterAt(placed)) : current;
}

template <std::ranges::input_range Motions>
auto product_of(const display::List& list, display::Evaluation& evaluation, std::uint32_t part, Motions&& motions, std::span<const double> values) -> ON_Xform {
    return std::ranges::fold_left(std::forward<Motions>(motions), ON_Xform::IdentityTransformation, [&](const ON_Xform& product, const RasmRhinoMotion& motion) {
        return ON_Xform{product * display::motion_of(list, evaluation, part, motion, run_of(values, motion))};
    });
}

auto placement_of(const display::List& list, display::Evaluation& evaluation, std::uint32_t part, std::span<const double> values) -> ON_Xform {
    return product_of(list, evaluation, part, display::slice(list.rows.motions, list.rows.parts[part].motions), values);
}

auto outer_of(const display::List& list, display::Evaluation& evaluation, std::uint32_t part, std::span<const double> values) -> ON_Xform {
    const display::Rows& rows = list.rows;
    const std::span<const RasmRhinoMotion> listed = motions_of(rows, part);
    const std::span<const std::uint32_t> written = rows.writes[part];
    const auto outside = [&](const RasmRhinoMotion& motion) {
        return std::ranges::none_of(listed, [&](const RasmRhinoMotion& held) { return display::same(rows, motion, rows, held); })
               && std::ranges::none_of(display::indices_of(motion.components), [written](std::uint32_t component) { return std::ranges::contains(written, component); });
    };
    return product_of(list, evaluation, part, display::slice(rows.motions, rows.parts[part].motions) | std::views::filter(outside), values);
}

// --- [CONSTRAINTS]

template <typename Shape>
auto transform_shape(Shape shape, const ON_Xform& outer) -> std::expected<Constraint, Refusal> {
    return shape.Transform(outer) ? std::expected<Constraint, Refusal>{std::move(shape)} : std::unexpected{Refusal::Invalid};
}

auto transform_constraint(Constraint constraint, const ON_Xform& outer) -> std::expected<Constraint, Refusal> {
    return outer.IsIdentity() ? std::expected<Constraint, Refusal>{std::move(constraint)}
                              : std::move(constraint)
                                    .visit<std::expected<Constraint, Refusal>>(Overloaded{
                                        [](std::monostate held) { return Constraint{held}; },
                                        [&outer](const ON_Line& line) { return transform_shape(line, outer); },
                                        [&outer](const ON_Arc& arc) { return transform_shape(arc, outer); },
                                        [&outer](const ON_Circle& circle) { return transform_shape(circle, outer); },
                                        [&outer](const ON_Plane& plane) { return transform_shape(plane, outer); },
                                        [&outer](const ON_Sphere& sphere) { return transform_shape(sphere, outer); },
                                        [&outer](ON_Cylinder cylinder) -> std::expected<Constraint, Refusal> {
                                            const double stretch = (outer * cylinder.circle.plane.zaxis).Length();
                                            cylinder.height[0] *= stretch;
                                            cylinder.height[1] *= stretch;
                                            return cylinder.circle.Transform(outer) ? std::expected<Constraint, Refusal>{cylinder} : std::unexpected{Refusal::Invalid};
                                        },
                                        [&outer](const Geometric& geometric) -> std::expected<Constraint, Refusal> {
                                            std::unique_ptr<ON_Geometry> duplicate{geometric.geometry->Duplicate()};
                                            return duplicate && duplicate->Transform(outer) ? std::expected<Constraint, Refusal>{Geometric{
                                                                                                  .geometry = std::move(duplicate),
                                                                                                  .offset = geometric.offset,
                                                                                                  .wire_density = geometric.wire_density,
                                                                                                  .face = geometric.face,
                                                                                              }}
                                                                                            : std::unexpected{Refusal::Invalid};
                                        },
                                        [](ConstructionPlane held) { return Constraint{held}; },
                                        [](TargetPlane held) { return Constraint{held}; },
                                        [&outer](VirtualPlane held) -> std::expected<Constraint, Refusal> {
                                            return held.plane.Transform(outer) ? std::expected<Constraint, Refusal>{held} : std::unexpected{Refusal::Invalid};
                                        },
                                    });
}

auto rail_of(const display::List& list, display::Evaluation& evaluation, std::uint32_t part, const RasmRhinoRail& rail, display::Source source) -> std::shared_ptr<const ON_Geometry> {
    return rail.places.count != 0U ? std::shared_ptr<const ON_Geometry>{display::curve_of(list, evaluation, part, rail.places, rail.degree, 0U, source)} : list.rows.geometries[rail.geometry];
}

auto freedom_of(const display::List& list, display::Evaluation& evaluation, std::uint32_t part, const RasmRhinoMotion& motion, const ON_3dPoint& handle) -> Freedom {
    const ON_Plane plane = display::frame_at(list, evaluation, part, motion.plane, motion.origin, display::Source::Current);
    const std::array<ON_3dVector, coordinates> directions = directions_of(plane);
    const std::vector<std::size_t> axes = axes_of(motion.axes);
    const auto picked = axes | std::views::transform([&directions](std::size_t axis) { return directions[axis]; }) | std::ranges::to<std::vector>();
    const auto spanned = [&picked] -> Freedom {
        return picked.size() == 1U   ? Freedom{.normals = {}, .directions = picked, .open = false}
               : picked.size() == 2U ? Freedom{.normals = {ON_CrossProduct(picked[0], picked[1])}, .directions = {}, .open = false}
                                     : Freedom{.normals = {}, .directions = {}, .open = true};
    };
    if (motion.kind != RasmRhinoMotionKindAlong && motion.components.count >= display::plane_components) {
        return Freedom{.normals = {}, .directions = {}, .open = true};
    }
    switch (motion.kind) {
    case RasmRhinoMotionKindTranslate:
        return spanned();
    case RasmRhinoMotionKindRotate:
        return picked.size() == 1U ? Freedom{.normals = picked, .directions = {}, .open = false} : Freedom{.normals = {}, .directions = {}, .open = true};
    case RasmRhinoMotionKindScale:
        return motion.components.count == 1U && picked.size() > 1U ? Freedom{.normals = {}, .directions = {handle - plane.origin}, .open = handle.DistanceTo(plane.origin) <= ON_ZERO_TOLERANCE}
                                                                   : spanned();
    case RasmRhinoMotionKindAlong: {
        const std::shared_ptr<const ON_Geometry> rail = rail_of(list, evaluation, part, list.rows.rails[motion.rail], display::Source::Current);
        const ON_Curve* const curve = ON_Curve::Cast(rail.get());
        ON_Plane flat;
        return curve != nullptr && curve->IsPlanar(&flat) ? Freedom{.normals = {flat.zaxis}, .directions = {}, .open = false} : Freedom{.normals = {}, .directions = {}, .open = true};
    }
    }
    unreachable_enumerator();
}

auto common_constraint_of(std::span<const Freedom> freedoms, const ON_3dPoint& handle) -> Constraint {
    const auto normals = freedoms | std::views::transform(&Freedom::normals) | std::views::join | std::ranges::to<std::vector>();
    const auto directions = freedoms | std::views::transform(&Freedom::directions) | std::views::join | std::ranges::to<std::vector>();
    const auto crossing = std::ranges::find_if(directions, [&directions](const ON_3dVector& direction) { return directions.front().IsParallelTo(direction) == 0; });
    const std::optional<ON_3dVector> normal = !normals.empty()               ? std::optional{normals.front()}
                                              : directions.empty()           ? std::nullopt
                                              : crossing == directions.end() ? std::nullopt
                                                                             : std::optional{ON_CrossProduct(directions.front(), *crossing)};
    const bool open = std::ranges::any_of(freedoms, &Freedom::open);
    return open || (directions.empty() && normals.empty()) ? Constraint{std::monostate{}}
           : !normal                                       ? Constraint{ON_Line{handle, handle + directions.front()}}
           : std::ranges::all_of(normals, [&normal](const ON_3dVector& held) { return held.IsParallelTo(*normal) != 0; })
                   && std::ranges::all_of(directions, [&normal](const ON_3dVector& held) { return held.IsPerpendicularTo(*normal); })
               ? Constraint{ON_Plane{handle, *normal}}
               : Constraint{std::monostate{}};
}

auto turning_of(const ON_Plane& plane, const ON_3dVector& axis, const ON_3dPoint& handle) -> Constraint {
    const ON_3dPoint center = ON_Line{plane.origin, plane.origin + axis}.ClosestPointTo(handle);
    const double radius = center.DistanceTo(handle);
    return radius > ON_ZERO_TOLERANCE ? Constraint{ON_Circle{ON_Plane{center, axis}, radius}} : Constraint{ON_Plane{plane.origin, axis}};
}

auto scaling_of(const RasmRhinoMotion& motion, const ON_Plane& plane, const std::array<ON_3dVector, coordinates>& directions, std::span<const std::size_t> axes, const ON_3dPoint& handle)
    -> Constraint {
    return motion.components.count == 1U && axes.size() > 1U ? (handle.DistanceTo(plane.origin) > ON_ZERO_TOLERANCE ? Constraint{ON_Line{plane.origin, handle}} : Constraint{std::monostate{}})
           : axes.size() == 1U                               ? Constraint{ON_Line{plane.origin, plane.origin + directions[axes[0]]}}
           : axes.size() == 2U                               ? Constraint{ON_Plane{plane.origin, directions[axes[0]], directions[axes[1]]}}
                                                             : Constraint{std::monostate{}};
}

auto motion_constraint_of(const display::List& list, display::Evaluation& evaluation, std::uint32_t part, const RasmRhinoMotion& motion, const ON_3dPoint& handle) -> Constraint {
    const ON_Plane plane = display::frame_at(list, evaluation, part, motion.plane, motion.origin, display::Source::Current);
    const std::array<ON_3dVector, coordinates> directions = directions_of(plane);
    const std::vector<std::size_t> axes = axes_of(motion.axes);
    if (motion.kind != RasmRhinoMotionKindAlong && motion.components.count >= display::plane_components) {
        return std::monostate{};
    }
    switch (motion.kind) {
    case RasmRhinoMotionKindTranslate:
        return axes.size() == 1U   ? Constraint{ON_Line{handle, handle + directions[axes[0]]}}
               : axes.size() == 2U ? Constraint{ON_Plane{handle, directions[axes[0]], directions[axes[1]]}}
                                   : Constraint{std::monostate{}};
    case RasmRhinoMotionKindRotate:
        return axes.size() == 1U ? turning_of(plane, directions[axes[0]], handle) : Constraint{std::monostate{}};
    case RasmRhinoMotionKindScale:
        return scaling_of(motion, plane, directions, axes, handle);
    case RasmRhinoMotionKindAlong: {
        std::shared_ptr<const ON_Geometry> rail = rail_of(list, evaluation, part, list.rows.rails[motion.rail], display::Source::Current);
        return rail ? Constraint{Geometric{.geometry = std::move(rail), .offset = 0.0, .wire_density = -1, .face = -1}} : Constraint{std::monostate{}};
    }
    }
    unreachable_enumerator();
}

auto shape_of(const display::List& list, display::Evaluation& evaluation, std::uint32_t part, std::span<const RasmRhinoMotion> motions, const ON_3dPoint& handle) -> Constraint {
    return motions.size() == 1U
               ? motion_constraint_of(list, evaluation, part, motions.front(), handle)
               : common_constraint_of(
                     motions | std::views::transform([&](const RasmRhinoMotion& motion) { return freedom_of(list, evaluation, part, motion, handle); }) | std::ranges::to<std::vector>(), handle);
}

auto drag_constraint_of(
    const display::List& list, display::Evaluation& evaluation, std::uint32_t part, const RasmRhinoDrag& drag, const ON_Xform& outer, const ON_Xform& motions, const ON_3dPoint& start)
    -> std::expected<Constraint, Refusal> {
    const RasmRhinoConstraint& stated = drag.constraint;
    const RasmRhinoConstraintData& data = stated.data;
    const auto as = []<typename Shape>(Shape shape) { return Constraint{std::move(shape)}; };
    const auto to_outer = [&outer](Constraint shape) { return transform_constraint(std::move(shape), outer); };
    switch (stated.kind) {
    case RasmRhinoConstraintKindNone:
        return transform_constraint(shape_of(list, evaluation, part, display::slice(list.rows.motions, drag.motions), motions.Inverse() * start), motions);
    case RasmRhinoConstraintKindLine:
        return line_of(data.line).transform(as).and_then(to_outer);
    case RasmRhinoConstraintKindArc:
        return arc_of(data.arc).transform(as).and_then(to_outer);
    case RasmRhinoConstraintKindCircle:
        return circle_of(data.circle).transform(as).and_then(to_outer);
    case RasmRhinoConstraintKindPlane:
        return plane_of(data.plane).transform(as).and_then(to_outer);
    case RasmRhinoConstraintKindSphere:
        return sphere_of(data.sphere).transform(as).and_then(to_outer);
    case RasmRhinoConstraintKindCylinder:
        return cylinder_of(data.cylinder).transform(as).and_then(to_outer);
    case RasmRhinoConstraintKindGeometry:
        return to_outer(Geometric{.geometry = list.rows.geometries[data.geometry], .offset = stated.offset, .wire_density = stated.wire_density, .face = stated.face});
    case RasmRhinoConstraintKindConstructionPlane:
        return ConstructionPlane{};
    case RasmRhinoConstraintKindTargetPlane:
        return TargetPlane{};
    case RasmRhinoConstraintKindVirtualPlane:
        return plane_of(data.plane).transform([](const ON_Plane& plane) { return Constraint{VirtualPlane{.plane = plane}}; }).and_then(to_outer);
    }
    unreachable_enumerator();
}

auto base_object_of(const RasmRhinoObject& object) -> std::expected<std::optional<CRhinoObjRef>, Refusal> {
    return object.document == CRhinoDoc::NullRuntimeSerialNumber ? std::expected<std::optional<CRhinoObjRef>, Refusal>{std::nullopt}
                                                                 : object_of(object).transform([](const CRhinoObject& held) { return std::optional{CRhinoObjRef{&held}}; });
}

auto previews_of(const display::Rows& rows, const RasmRhinoDrag& drag, std::uint32_t document) -> std::vector<CRhinoObjRef> {
    return display::slice(rows.objects, drag.previews) | std::views::transform([document](const ON_UUID& id) { return present(CRhinoObject::FromId(document, id), Refusal::Missing); })
           | std::views::filter([](const std::expected<std::reference_wrapper<const CRhinoObject>, Refusal>& found) { return found.has_value(); })
           | std::views::transform([](const std::expected<std::reference_wrapper<const CRhinoObject>, Refusal>& found) { return CRhinoObjRef{&found->get()}; }) | std::ranges::to<std::vector>();
}

auto settings_of(const display::List& list, display::Evaluation& evaluation, std::uint32_t part, const ON_Xform& outer, const ON_Xform& motions, const ON_3dPoint& start, std::uint32_t document)
    -> std::expected<Settings, Refusal> {
    const display::Rows& rows = list.rows;
    return drag_of(rows, part)
        .transform([&](const RasmRhinoDrag& drag) {
            return build_from(
                [&](Constraint constraint, std::optional<CRhinoObjRef> base_object) {
                    const std::vector<ON_3dPoint> base = points_of(list, evaluation, part, drag.base, outer);
                    return Settings{
                        .constraint = std::move(constraint),
                        .base = base.empty() ? std::nullopt : std::optional{base.front()},
                        .base_object = std::move(base_object),
                        .distance = drag.distance.count == 0U ? std::nullopt : std::optional{display::evaluate(list, evaluation, part, rows.scalars[drag.distance.first])},
                        .snap_points = points_of(list, evaluation, part, drag.snap_points, outer),
                        .construction_points = points_of(list, evaluation, part, drag.construction_points, outer),
                        .previews = previews_of(rows, drag, document),
                        .flags = drag.flags,
                        .elevator = drag.elevator,
                    };
                },
                drag_constraint_of(list, evaluation, part, drag, outer, motions, start),
                base_object_of(drag.base_object));
        })
        .value_or(std::expected<Settings, Refusal>{Settings{
            .constraint = std::monostate{},
            .base = std::nullopt,
            .base_object = std::nullopt,
            .distance = std::nullopt,
            .snap_points = {},
            .construction_points = {},
            .previews = {},
            .flags = 0U,
            .elevator = 0,
        }});
}

// --- [PROJECTIONS]

auto offset_of(const ON_3dPoint& point, ON_3dVector normal, double offset) -> ON_3dPoint { return normal.Unitize() ? point + (offset * normal) : point; }

auto nearest_on(const ON_Curve& curve, const ON_3dPoint& point, const Geometric&) -> std::optional<ON_3dPoint> {
    double parameter = 0.0;
    return curve.GetClosestPoint(point, &parameter) ? std::optional{curve.PointAt(parameter)} : std::nullopt;
}

auto nearest_on(const ON_Surface& surface, const ON_3dPoint& point, const Geometric&) -> std::optional<ON_3dPoint> {
    ON_2dPoint uv = ON_2dPoint::Origin;
    return surface.GetClosestPoint(point, &uv.x, &uv.y) ? std::optional{surface.PointAt(uv.x, uv.y)} : std::nullopt;
}

auto nearest_on(const ON_Brep& brep, const ON_3dPoint& point, const Geometric& geometric) -> std::optional<ON_3dPoint> {
    ON_2dPoint uv = ON_2dPoint::Origin;
    ON_COMPONENT_INDEX component;
    ON_3dPoint found;
    return geometric.face >= 0 && geometric.face < brep.m_F.Count()
               ? (RhinoBrepFaceClosestPoint(brep.m_F[geometric.face], point, &uv.x, &uv.y) ? std::optional{brep.m_F[geometric.face].PointAt(uv.x, uv.y)} : std::nullopt)
               : (RhinoBrepClosestPoint(brep, point, &component, &uv.x, &uv.y, &found) ? std::optional{found} : std::nullopt);
}

auto nearest_on(const ON_Mesh& mesh, const ON_3dPoint& point, const Geometric& geometric) -> std::optional<ON_3dPoint> {
    ON_MESH_POINT found;
    ON_3dVector normal = ON_3dVector::ZeroVector;
    return mesh.GetClosestPoint(point, &found)
               ? std::optional{offset_of(
                     found.m_P, found.m_face_index >= 0 && mesh.m_F[found.m_face_index].ComputeFaceNormal(ON_3dPointListRef{&mesh}, normal) ? normal : ON_3dVector::ZeroVector, geometric.offset)}
               : std::nullopt;
}

auto nearest_on(const ON_SubD& subd, const ON_3dPoint& point, const Geometric& geometric) -> std::optional<ON_3dPoint> {
    ON_SubDComponentParameter at;
    ON_3dPoint found;
    ON_SurfaceValues values;
    return subd.GetClosestPoint(point, at, found)
               ? std::optional{offset_of(
                     found, subd.EvaluateSurface(at, 1U, values) ? ON_CrossProduct(values.Derivative(1U, 0U), values.Derivative(0U, 1U)) : ON_3dVector::ZeroVector, geometric.offset)}
               : std::nullopt;
}

template <typename Shape, typename... Rest>
auto project(const Geometric& geometric, const ON_3dPoint& point) -> std::optional<ON_3dPoint> {
    const Shape* const shape = Shape::Cast(geometric.geometry.get());
    if constexpr (sizeof...(Rest) == 0U) {
        return shape == nullptr ? std::nullopt : nearest_on(*shape, point, geometric);
    } else {
        return shape == nullptr ? project<Rest...>(geometric, point) : nearest_on(*shape, point, geometric);
    }
}

auto closest(const Settings& settings, const ON_3dPoint& point, const CRhinoViewport& viewport) -> ON_3dPoint {
    return settings.constraint.visit(Overloaded{
        [&point](std::monostate) { return point; },
        [&point](const ON_Line& line) { return line.ClosestPointTo(point); },
        [&point](const ON_Arc& arc) { return arc.ClosestPointTo(point); },
        [&point](const ON_Circle& circle) { return circle.ClosestPointTo(point); },
        [&point](const ON_Plane& plane) { return plane.ClosestPointTo(point); },
        [&point](const ON_Sphere& sphere) { return sphere.ClosestPointTo(point); },
        [&point](const ON_Cylinder& cylinder) { return cylinder.ClosestPointTo(point); },
        [&point](const Geometric& geometric) { return project<ON_Curve, ON_Surface, ON_Brep, ON_Mesh, ON_SubD>(geometric, point).value_or(point); },
        [&](ConstructionPlane) {
            ON_Plane plane = viewport.ConstructionPlane().m_plane;
            if (has_flag(settings.flags, RasmRhinoDragFlagBitsThroughBase) && settings.base) {
                plane.SetOrigin(*settings.base);
            }
            return plane.ClosestPointTo(point);
        },
        [&](TargetPlane) { return ON_Plane{viewport.VP().TargetPoint(), viewport.VP().CameraZ()}.ClosestPointTo(point); },
        [&point](const VirtualPlane& plane) { return plane.plane.ClosestPointTo(point); },
    });
}

// --- [VIEWS]

auto evaluation_at(display::List& list, const CRhinoViewport& viewport, display::Clock::time_point now) -> std::expected<std::reference_wrapper<display::Evaluation>, Refusal> {
    return require(std::ranges::contains(list.evaluations, viewport.RuntimeSerialNumber(), &display::Evaluation::viewport), Refusal::Declined)
        .and_then([&viewport] { return present(viewport.DisplayPipeline(), Refusal::Declined); })
        .transform([&list, now](CRhinoDisplayPipeline& pipeline) { return std::ref(display::evaluation_of(list, pipeline, now)); });
}

auto gauge_of(const CRhinoViewport& viewport, const RasmRhinoPart& part, double dpi) -> std::optional<ON_Xform> {
    ON_Xform screen;
    return part.frame_kind == RasmRhinoFrameKindScreen                   ? std::optional{ON_Xform::IdentityTransformation}
           : viewport.VP().GetXform(ON::world_cs, ON::screen_cs, screen) ? std::optional{ON_Xform::DiagonalTransformation(1.0 / dpi, 1.0 / dpi, 1.0) * screen}
                                                                         : std::nullopt;
}

auto pixel_of(const ON_Xform& gauge, const ON_3dPoint& point) -> ON_2dPoint {
    const ON_3dPoint seen = gauge * point;
    return ON_2dPoint{seen.x, seen.y};
}

auto trackball_of(const CRhinoViewport& viewport, const ON_3dPoint& from, const ON_3dPoint& to) -> std::optional<std::array<ON_3dVector, 2>> {
    ON_Xform screen;
    const auto vector = [&](const ON_3dPoint& point) {
        const ON_3dPoint seen = screen * point;
        return viewport.MouseTrackballVector(static_cast<int>(std::lround(seen.x)), static_cast<int>(std::lround(seen.y)));
    };
    return viewport.VP().GetXform(ON::world_cs, ON::screen_cs, screen) ? std::optional{std::array{vector(from), vector(to)}} : std::nullopt;
}

auto part_of(const display::Rows& rows, std::uint32_t primitive) -> std::uint32_t {
    return static_cast<std::uint32_t>(
        std::ranges::distance(rows.parts.begin(), std::ranges::find_if(rows.parts, [primitive](const RasmRhinoPart& part) { return display::contains(part.primitives, primitive); })));
}

auto rulers_on(const display::Rows& rows, std::uint32_t rail) {
    return std::views::indices(static_cast<std::uint32_t>(rows.primitives.size())) | std::views::filter([&rows, rail](std::uint32_t primitive) {
               return rows.primitives[primitive].kind == RasmRhinoPrimitiveKindRuler && rows.primitives[primitive].data.ruler.rail == rail;
           });
}

auto rails_of(const display::Rows& rows, std::optional<std::uint32_t> part, std::uint32_t component) -> std::vector<std::uint32_t> {
    return motions_of(rows, part)
           | std::views::filter([component](const RasmRhinoMotion& motion) { return motion.kind == RasmRhinoMotionKindAlong && display::contains(motion.components, component); })
           | std::views::transform(&RasmRhinoMotion::rail) | std::ranges::to<std::vector>();
}

// --- [INCREMENTS]

auto legible_tick(const display::List& list, display::Evaluation& evaluation, std::uint32_t rail, std::uint32_t primitive, double value, const ON_Xform& gauge) -> std::optional<double> {
    const display::Rows& rows = list.rows;
    const std::uint32_t owner = part_of(rows, primitive);
    const ON_Xform sized = evaluation.placements[owner].sized;
    for (const RasmRhinoGraduation& graduation : display::slice(rows.graduations, rows.primitives[primitive].data.ruler.graduations)) {
        const double tick = graduation.step / static_cast<double>(std::max(graduation.divisions, 1U));
        const std::array<double, 2> values{value, value + tick};
        std::array<ON_3dPoint, 2> points{};
        std::array<ON_3dVector, 2> tangents{};
        display::sample(list, evaluation, owner, rows.rails[rail], values, points, tangents);
        if (graduation.marks.count == 0U && tick > 0.0 && points[0].IsValid() && points[1].IsValid() && pixel_of(gauge, sized * points[0]).DistanceTo(pixel_of(gauge, sized * points[1])) >= 1.0) {
            return tick;
        }
    }
    return std::nullopt;
}

auto adaptive_of(const display::List& list, display::Evaluation& evaluation, std::uint32_t part, std::uint32_t component, const ON_Xform& gauge) -> std::optional<double> {
    const display::Rows& rows = list.rows;
    const double value = list.values[component].current;
    for (const std::uint32_t rail : rails_of(rows, part, component)) {
        for (const std::uint32_t primitive : rulers_on(rows, rail)) {
            if (const std::optional<double> tick = legible_tick(list, evaluation, rail, primitive, value, gauge)) {
                return tick;
            }
        }
    }
    return std::nullopt;
}

auto increment_of(const display::List& list, display::Evaluation& evaluation, std::optional<std::uint32_t> part, std::uint32_t component, std::optional<ON_Xform> gauge) -> double {
    const RasmRhinoComponent& row = list.rows.components[component];
    return has_flag(row.flags, RasmRhinoComponentFlagBitsAdaptive) && part && gauge ? adaptive_of(list, evaluation, *part, component, *gauge).value_or(row.increment) : row.increment;
}

auto increments_of(const display::List& list, display::Evaluation& evaluation, std::optional<std::uint32_t> part, std::span<const std::uint32_t> components, std::optional<ON_Xform> gauge)
    -> std::vector<double> {
    return components | std::views::transform([&](std::uint32_t component) { return increment_of(list, evaluation, part, component, gauge); }) | std::ranges::to<std::vector>();
}

auto gears_of() -> std::array<double, 2> {
    const CRhinoAppModelAidSettings& aids = RhinoApp().AppSettings().ModelAidSettings();
    const auto ratio = [&aids](double step) { return std::isnormal(aids.m_nudge_key_step) && std::isnormal(step) ? step / aids.m_nudge_key_step : 1.0; };
    return {ratio(aids.m_shift_nudge_key_step), ratio(aids.m_ctrl_nudge_key_step)};
}

auto gear_of(const Hold& held, std::uint32_t modifiers) -> double {
    const auto holds = [modifiers](NSEventModifierFlags flag) { return (static_cast<NSEventModifierFlags>(modifiers) & flag) != 0U; };
    return (holds(NSEventModifierFlagShift) ? held.gears[0] : 1.0) * (holds(NSEventModifierFlagCommand) ? held.gears[1] : 1.0);
}

// --- [INVERSES]

auto angle_between(const ON_3dVector& from, const ON_3dVector& to, const ON_3dVector& axis) -> std::optional<double> {
    const ON_3dVector start = from - ((from * axis) * axis);
    const ON_3dVector end = to - ((to * axis) * axis);
    return start.IsTiny() || end.IsTiny() ? std::nullopt : std::optional{std::atan2(ON_CrossProduct(start, end) * axis, start * end)};
}

auto nearest_turn(double angle, double reference) -> double { return angle + (2.0 * std::numbers::pi * std::round((reference - angle) / (2.0 * std::numbers::pi))); }

auto solve_frame(const RasmRhinoMotion& motion, std::span<const double> initial, const ON_3dPoint& start, const ON_3dPoint& pointer, const ON_Line& ray) -> std::optional<std::vector<double>> {
    const GUMBALL_MODE mode = gumball_modes[std::to_underlying(motion.kind)][motion.axes % axis_masks];
    const ON_Plane before = plane_from(initial);
    CRhinoGumballFrame frame;
    if (mode == gb_mode_nothing || !frame.SetFromPlane(before)) {
        return std::nullopt;
    }
    const ON_3dPoint target = [&] {
        ON_3dPoint to = pointer;
        return frame.GetDragToPoint(mode, pointer, ray, to) ? to : pointer;
    }();
    CRhinoGumballFrame dragged;
    ON_Line line;
    ON_Xform xform;
    ON_Plane after = before;
    return frame.DragTo(mode, CRhinoGumballDragSettings{}, start, target, dragged, line) && CRhinoGumballFrame::GetXform(frame, dragged, 0, xform) && after.Transform(xform)
               ? std::optional{std::vector{after.origin.x, after.origin.y, after.origin.z, after.xaxis.x, after.xaxis.y, after.xaxis.z, after.yaxis.x, after.yaxis.y, after.yaxis.z}}
               : std::nullopt;
}

auto along_of(const display::List& list, display::Evaluation& evaluation, std::uint32_t part, const RasmRhinoMotion& motion, const ON_3dPoint& point, double current) -> std::optional<double> {
    const RasmRhinoRail& rail = list.rows.rails[motion.rail];
    const std::shared_ptr<const ON_Geometry> held = rail_of(list, evaluation, part, rail, display::Source::Current);
    const ON_Curve* const curve = ON_Curve::Cast(held.get());
    double parameter = 0.0;
    if (curve == nullptr || !curve->GetClosestPoint(point, &parameter)) {
        return std::nullopt;
    }
    const ON_Interval domain = curve->Domain();
    const std::optional<double> fraction = has_flag(rail.flags, RasmRhinoRailFlagBitsByLength) ? [&] -> std::optional<double> {
        const ON_Interval head{domain.Min(), parameter};
        double whole = 0.0;
        double reached = 0.0;
        return !curve->GetLength(&whole) || !std::isnormal(whole) ? std::nullopt
               : head.Length() <= 0.0                             ? std::optional{0.0}
               : curve->GetLength(&reached, 1.0e-8, &head)        ? std::optional{reached / whole}
                                                                  : std::nullopt;
    }()
        : std::optional{domain.NormalizedParameterAt(parameter)};
    const bool logarithmic = has_flag(rail.flags, RasmRhinoRailFlagBitsLogarithmic);
    const auto scaled = [logarithmic](double value) { return logarithmic ? std::log(value) : value; };
    const ON_Interval scale{scaled(display::evaluate(list, evaluation, part, rail.from)), scaled(display::evaluate(list, evaluation, part, rail.to))};
    return fraction.transform([&](double reached) {
        const double turned = curve->IsClosed() ? reached + std::round(scale.NormalizedParameterAt(scaled(current)) - reached) : reached;
        const double position = scale.ParameterAt(turned);
        return logarithmic ? std::exp(position) : position;
    });
}

auto position_of(const SolveContext& solving, std::size_t index, double value) -> double {
    return display::motion_value_of(solving.list, solving.evaluation, solving.part, solving.motion, index, value, display::Source::Current);
}

auto value_of(const SolveContext& solving, std::size_t index, double value) -> double {
    return unmap(solving.list, solving.evaluation, solving.part, solving.motion, index, value, solving.current[index]);
}

template <std::invocable<std::size_t, std::size_t> Solve>
auto each_of(const SolveContext& solving, Solve solve) -> std::vector<double> {
    std::vector<double> next = solving.current | std::ranges::to<std::vector>();
    for (const auto [index, axis] : std::views::zip(std::views::iota(0UZ), solving.axes)) {
        next[index] = std::invoke(solve, index, axis);
    }
    return next;
}

auto solve_translation(const SolveContext& solving, const std::optional<ON_3dPoint>& base) -> std::vector<double> {
    return each_of(solving, [&](std::size_t index, std::size_t axis) {
        const ON_3dVector& direction = solving.directions[axis];
        return value_of(solving, index, base ? (solving.pointer - *base) * direction : position_of(solving, index, solving.initial[index]) + ((solving.pointer - solving.start) * direction));
    });
}

auto roll_of(const SolveContext& solving, const std::array<ON_3dVector, 2>& trackball, const ON_Xform& carried) -> std::optional<std::array<double, coordinates>> {
    ON_Xform rolled;
    rolled.Rotation(carried * trackball[0], carried * trackball[1], solving.plane.origin);
    const ON_Xform basis = ON_Xform::RotationTransformation(ON_Plane::World_xy, solving.plane);
    const ON_Xform local = basis.Inverse() * rolled * display::motion_of(solving.list, solving.evaluation, solving.part, solving.motion, solving.current) * basis;
    ON_3dVector translation;
    ON_Xform rotation;
    double yaw = 0.0;
    double pitch = 0.0;
    double roll = 0.0;
    return local.Inverse().DecomposeRigid(translation, rotation) != 0 && rotation.GetYawPitchRoll(yaw, pitch, roll) ? std::optional{std::array{-roll, -pitch, -yaw}} : std::nullopt;
}

auto solve_rotation(const SolveContext& solving, const std::optional<std::array<ON_3dVector, 2>>& trackball, const ON_Xform& carried) -> std::vector<double> {
    if (solving.axes.size() == 1U) {
        const ON_Xform moved = display::motion_of(solving.list, solving.evaluation, solving.part, solving.motion, solving.current)
                               * display::motion_of(solving.list, solving.evaluation, solving.part, solving.motion, solving.initial).Inverse();
        return each_of(solving, [&](std::size_t index, std::size_t axis) {
            return angle_between((moved * solving.start) - solving.plane.origin, solving.pointer - solving.plane.origin, solving.directions[axis])
                .transform([&](double delta) { return value_of(solving, index, position_of(solving, index, solving.current[index]) + delta); })
                .value_or(solving.current[index]);
        });
    }
    return trackball.and_then([&](const std::array<ON_3dVector, 2>& rolling) { return roll_of(solving, rolling, carried); })
        .transform([&](const std::array<double, coordinates>& angles) {
            return each_of(solving, [&](std::size_t index, std::size_t axis) { return value_of(solving, index, nearest_turn(angles[axis], position_of(solving, index, solving.current[index]))); });
        })
        .value_or(solving.current | std::ranges::to<std::vector>());
}

auto ratio_of(const ON_Line& line, const ON_3dPoint& pointer, const ON_3dPoint& start) -> std::optional<double> {
    double at_pointer = 0.0;
    double at_start = 0.0;
    return line.ClosestPointTo(pointer, &at_pointer) && line.ClosestPointTo(start, &at_start) && std::fabs(at_start) > ON_ZERO_TOLERANCE ? std::optional{at_pointer / at_start} : std::nullopt;
}

auto scale_along(const SolveContext& solving, std::size_t index, const ON_Line& line) -> double {
    return ratio_of(line, solving.pointer, solving.start)
        .transform([&](double by) { return value_of(solving, index, position_of(solving, index, solving.initial[index]) * by); })
        .value_or(solving.current[index]);
}

auto solve_scale(const SolveContext& solving) -> std::vector<double> {
    const ON_3dPoint& origin = solving.plane.origin;
    return solving.current.size() == 1U && solving.axes.size() > 1U
               ? std::vector{solving.start.DistanceTo(origin) > ON_ZERO_TOLERANCE ? scale_along(solving, 0U, ON_Line{origin, solving.start}) : solving.current[0]}
               : each_of(solving, [&](std::size_t index, std::size_t axis) { return scale_along(solving, index, ON_Line{origin, origin + solving.directions[axis]}); });
}

auto solve_slide(const SolveContext& solving) -> std::vector<double> {
    std::vector<double> next = solving.current | std::ranges::to<std::vector>();
    next[0] = along_of(solving.list, solving.evaluation, solving.part, solving.motion, solving.pointer, solving.current[0]).value_or(solving.current[0]);
    return next;
}

auto solve_motion(const display::List& list,
                  display::Evaluation& evaluation,
                  std::uint32_t part,
                  const RasmRhinoMotion& motion,
                  std::span<const double> initial,
                  std::span<const double> current,
                  const Sample& sample,
                  const Carry& carry) -> std::vector<double> {
    const ON_Plane plane = display::frame_at(list, evaluation, part, motion.plane, motion.origin, display::Source::Current);
    const SolveContext solving{
        .list = list,
        .evaluation = evaluation,
        .motion = motion,
        .initial = initial,
        .current = current,
        .plane = plane,
        .directions = directions_of(plane),
        .axes = axes_of(motion.axes),
        .pointer = carry.pointer * sample.pointer,
        .start = carry.start * sample.start,
        .part = part,
    };
    if (motion.kind != RasmRhinoMotionKindAlong && current.size() >= display::plane_components) {
        ON_Line ray = sample.ray;
        return (ray.Transform(carry.pointer) ? solve_frame(motion, initial, solving.start, solving.pointer, ray) : std::nullopt).value_or(current | std::ranges::to<std::vector>());
    }
    switch (motion.kind) {
    case RasmRhinoMotionKindTranslate:
        return solve_translation(solving, sample.base.transform([&carry](const ON_3dPoint& point) { return carry.start * point; }));
    case RasmRhinoMotionKindRotate:
        return solve_rotation(solving, sample.trackball, carry.pointer);
    case RasmRhinoMotionKindScale:
        return solve_scale(solving);
    case RasmRhinoMotionKindAlong:
        return solve_slide(solving);
    }
    unreachable_enumerator();
}

auto invert(const display::List& list, display::Evaluation& evaluation, const Hold& held, const Sample& sample, std::span<const double> initials, std::span<const double> currents)
    -> std::vector<double> {
    const std::uint32_t part = *held.part;
    std::vector<double> requested = currents | std::ranges::to<std::vector>();
    const ON_Xform into = outer_of(list, evaluation, part, currents).Inverse();
    Carry carry{.pointer = into, .start = into};
    for (const RasmRhinoMotion& motion : motions_of(list.rows, held.part)) {
        const std::vector<double> next = solve_motion(list, evaluation, part, motion, run_of(initials, motion), run_of(currents, motion), sample, carry);
        std::ranges::copy(next, std::ranges::next(requested.begin(), static_cast<std::ptrdiff_t>(motion.components.first)));
        carry = Carry{
            .pointer = display::motion_of(list, evaluation, part, motion, next).Inverse() * carry.pointer,
            .start = display::motion_of(list, evaluation, part, motion, run_of(initials, motion)).Inverse() * carry.start,
        };
    }
    return requested;
}

// --- [LIMITS]

auto limit_of(const display::List& list, display::Evaluation& evaluation, std::optional<std::uint32_t> part, std::uint32_t component) -> ON_Interval {
    const display::Rows& rows = list.rows;
    const std::vector<std::uint32_t> order = order_of(rows, part);
    const std::size_t pair = static_cast<std::size_t>(std::ranges::distance(order.begin(), std::ranges::find(order, component)));
    const std::span<const RasmRhinoScalar> limits =
        drag_of(rows, part).transform([&rows](const RasmRhinoDrag& drag) { return display::slice(rows.scalars, drag.limits); }).value_or(std::span<const RasmRhinoScalar>{});
    return pair < order.size() && limits.size() >= (2U * pair) + 2U
               ? ascending(ON_Interval{display::evaluate(list, evaluation, *part, limits[2U * pair]), display::evaluate(list, evaluation, *part, limits[(2U * pair) + 1U])})
               : ascending(range_of(rows.components[component]));
}

auto round_to(const RasmRhinoComponent& component, double increment, double value) -> double {
    const double ratio = (component.range.t0 + increment) / component.range.t0;
    return !(increment > 0.0) || !std::isfinite(increment) ? value
           : logarithmic(component)
               ? (std::isnormal(std::log(ratio)) && component.origin > 0.0 && value > 0.0 ? component.origin * std::pow(ratio, std::round(std::log(value / component.origin) / std::log(ratio)))
                                                                                          : value)
               : component.origin + (std::round((value - component.origin) / increment) * increment);
}

auto stepwise(const display::Rows& rows, std::uint32_t component) -> bool {
    const RasmRhinoFormat& format = rows.formats[rows.components[component].format];
    return format.kind == RasmRhinoFormatKindItem || (format.kind == RasmRhinoFormatKindNumber && format.digits == 0);
}

auto step_of(const display::Rows& rows, std::uint32_t component, double value) -> long {
    const RasmRhinoComponent& row = rows.components[component];
    return row.increment > 0.0 ? std::lround((value - row.origin) / row.increment) : std::lround(value);
}

// --- [MAGNETS]

auto tick_of(const display::List& list, display::Evaluation& evaluation, std::uint32_t owner, const RasmRhinoGraduation& graduation, double start, double value) -> std::optional<double> {
    const std::span<const RasmRhinoScalar> marks = display::slice(list.rows.scalars, graduation.marks);
    const auto marked = std::ranges::find_if(marks, [&](const RasmRhinoScalar& mark) { return display::equal(display::evaluate(list, evaluation, owner, mark), value); });
    return !marks.empty() ? (marked == marks.end() ? std::nullopt : std::optional{static_cast<double>(std::ranges::distance(marks.begin(), marked))})
           : graduation.step > 0.0 && display::equal(std::remainder(value, graduation.step), 0.0) ? std::optional{std::round((value - start) / graduation.step)}
                                                                                                  : std::nullopt;
}

auto ruler_label(const display::List& list, display::Evaluation& evaluation, std::uint32_t owner, const RasmRhinoRuler& ruler, double value, std::optional<const CRhinoDoc&> document)
    -> std::optional<ON_wString> {
    const double start = display::evaluate(list, evaluation, owner, list.rows.rails[ruler.rail].from);
    auto labels = display::slice(list.rows.graduations, ruler.graduations) | std::views::reverse | std::views::transform([&](const RasmRhinoGraduation& graduation) {
                      return tick_of(list, evaluation, owner, graduation, start, value).transform([&](double index) { return display::tick_label_of(list, graduation, value, index, document); });
                  })
                  | std::views::filter([](const std::optional<ON_wString>& label) { return label.has_value(); });
    return labels.empty() ? std::nullopt : labels.front();
}

auto over_ticks(const display::Marks& marks, const ON_Xform& sized, const ON_Xform& gauge, ON_2dPoint pointer, double pickbox_radius) -> bool {
    return std::ranges::any_of(marks.lines, [&](const ON_Line& line) {
        const ON_2dPoint from = pixel_of(gauge, sized * line.from);
        const ON_2dPoint to = pixel_of(gauge, sized * line.to);
        return ON_Line{ON_3dPoint{from.x, from.y, 0.0}, ON_3dPoint{to.x, to.y, 0.0}}.MinimumDistanceTo(ON_3dPoint{pointer.x, pointer.y, 0.0}) <= pickbox_radius;
    });
}

auto ruler_magnets_of(const display::List& list, display::Evaluation& evaluation, std::uint32_t primitive, const RasmRhinoFormat& format, std::optional<const CRhinoDoc&> document)
    -> std::vector<Magnet> {
    const std::uint32_t owner = part_of(list.rows, primitive);
    const RasmRhinoRuler& ruler = list.rows.primitives[primitive].data.ruler;
    return evaluation.marks[primitive].values | std::views::transform([&](double value) {
               return Magnet{.value = value, .name = ruler_label(list, evaluation, owner, ruler, value, document).value_or(display::format(list, format, value, document))};
           })
           | std::ranges::to<std::vector>();
}

auto candidates_of(const display::List& list,
                   display::Evaluation& evaluation,
                   std::uint32_t part,
                   std::uint32_t component,
                   const ON_Xform& gauge,
                   ON_2dPoint pointer,
                   double pickbox_radius,
                   std::optional<const CRhinoDoc&> document) -> std::vector<Magnet> {
    const display::Rows& rows = list.rows;
    const RasmRhinoFormat& format = rows.formats[rows.components[component].format];
    const auto named = [&](double value) { return Magnet{.value = value, .name = display::format(list, format, value, document)}; };
    std::vector<Magnet> found = drag_of(rows, part)
                                    .transform([&](const RasmRhinoDrag& drag) {
                                        return display::slice(rows.scalars, drag.snaps)
                                               | std::views::transform([&](const RasmRhinoScalar& snap) { return named(display::evaluate(list, evaluation, part, snap)); })
                                               | std::ranges::to<std::vector>();
                                    })
                                    .value_or(std::vector<Magnet>{});
    if (const std::optional<double> rest = rest_of(list, component)) {
        found.push_back(named(*rest));
    }
    const auto snapping = [&rows](std::uint32_t primitive) { return has_flag(rows.primitives[primitive].data.ruler.flags, RasmRhinoRulerFlagBitsSnaps); };
    const auto touched = [&](std::uint32_t primitive) { return over_ticks(evaluation.marks[primitive], evaluation.placements[part_of(rows, primitive)].sized, gauge, pointer, pickbox_radius); };
    found.append_range(rails_of(rows, part, component) | std::views::transform([&rows](std::uint32_t rail) { return rulers_on(rows, rail); }) | std::views::join | std::views::filter(snapping)
                       | std::views::filter(touched) | std::views::transform([&](std::uint32_t primitive) { return ruler_magnets_of(list, evaluation, primitive, format, document); })
                       | std::views::join);
    return found;
}

auto grab_point_of(const display::List& list, display::Evaluation& evaluation, const Hold& held, std::span<const double> values) -> ON_3dPoint {
    const std::uint32_t part = *held.part;
    return placement_of(list, evaluation, part, values) * placement_of(list, evaluation, part, values_of(list, &display::Value::initial)).Inverse() * held.start;
}

auto attract(const display::List& list,
             display::Evaluation& evaluation,
             const Hold& held,
             std::uint32_t component,
             std::span<const double> values,
             const ON_Interval& limit,
             const ON_Xform& gauge,
             const ON_2dPoint& pointer,
             std::optional<const CRhinoDoc&> document) -> std::optional<Magnet> {
    const auto pickbox_radius = static_cast<double>(display::style_of(list, evaluation, list.rows.parts[*held.part].style).pickbox_radius);
    const auto seen = [&](double value) {
        std::vector<double> trial = values | std::ranges::to<std::vector>();
        trial[component] = value;
        return pixel_of(gauge, grab_point_of(list, evaluation, held, trial));
    };
    const ON_2dPoint asked = seen(values[component]);
    std::vector<Magnet> found = candidates_of(list, evaluation, *held.part, component, gauge, pointer, pickbox_radius, document);
    std::erase_if(found, [&](const Magnet& magnet) { return !limit.Includes(magnet.value) || seen(magnet.value).DistanceTo(asked) > pickbox_radius; });
    const auto best = std::ranges::min_element(found, {}, [&](const Magnet& magnet) { return seen(magnet.value).DistanceTo(asked); });
    return best == found.end() ? std::nullopt : std::optional{*best};
}

// --- [HAPTICS]

auto perform(NSHapticFeedbackPattern pattern) -> void { [NSHapticFeedbackManager.defaultPerformer performFeedbackPattern:pattern performanceTime:NSHapticFeedbackPerformanceTimeDefault]; }

// --- [SETTLING]

auto document_of_hold(const Hold& held) -> std::optional<const CRhinoDoc&> {
    const CRhinoDoc* const document = CRhinoDoc::FromRuntimeSerialNumber(held.document);
    return document == nullptr ? std::nullopt : std::optional<const CRhinoDoc&>{*document};
}

auto apply_joins(display::List& list, display::Evaluation& evaluation, const Hold& held, std::uint32_t primary, std::span<const double> initials, std::vector<double> settled) -> std::vector<double> {
    const display::Rows& rows = list.rows;
    const std::vector<std::uint32_t> order = order_of(rows, held.part);
    const std::vector<std::uint32_t> members = drag_of(rows, held.part)
                                                   .transform([&](const RasmRhinoDrag& drag) {
                                                       return display::slice(rows.joins, drag.joins) | std::views::filter([&](const RasmRhinoJoin& join) {
                                                                  return display::equal(display::evaluate(list, evaluation, *held.part, join.when), 1.0)
                                                                         && !std::ranges::contains(order, join.component) && !std::ranges::contains(held.carried, join.component)
                                                                         && !is_locked(rows, join.component);
                                                              })
                                                              | std::views::transform(&RasmRhinoJoin::component) | std::ranges::to<std::vector>();
                                                   })
                                                   .value_or(std::vector<std::uint32_t>{});
    if (members.empty()) {
        return settled;
    }
    const ON_Interval own = limit_of(list, evaluation, held.part, primary);
    const std::optional<ON_Interval> window =
        std::ranges::fold_left(members, std::optional{ON_Interval{own.Min() - initials[primary], own.Max() - initials[primary]}}, [&](std::optional<ON_Interval> shared, std::uint32_t component) {
            const ON_Interval range = ascending(range_of(rows.components[component]));
            return shared.and_then(
                [&](ON_Interval open) { return open.Intersection(ON_Interval{range.Min() - initials[component], range.Max() - initials[component]}) ? std::optional{open} : std::nullopt; });
        });
    const double asked = settled[primary] - initials[primary];
    const double delta = window ? std::clamp(asked, window->Min(), window->Max()) : 0.0;
    if (!window || !window->Includes(asked)) {
        settled[primary] = initials[primary] + delta;
    }
    for (const std::uint32_t component : members) {
        settled[component] = initials[component] + delta;
    }
    return settled;
}

auto settle(display::List& list, display::Evaluation& evaluation, Hold& held, std::uint32_t primary, std::vector<double> requested, Settlement settled) -> void {
    const display::Rows& rows = list.rows;
    const std::vector<double> initials = values_of(list, &display::Value::initial);
    const std::vector<double> before = values_of(list, &display::Value::current);
    const std::vector<double> joint = apply_joins(list, evaluation, held, primary, initials, std::move(settled.values));
    const std::vector<std::uint32_t> order = order_of(rows, held.part);
    for (const std::uint32_t component : held.components | std::views::filter([&rows](std::uint32_t written) { return !is_locked(rows, written); })) {
        display::track(list, component, joint[component], std::ranges::contains(order, component) || component == primary ? requested[component] : joint[component]);
    }
    const bool engaged = settled.capture && (!held.capture || held.capture->name != settled.capture->name);
    const bool leveled = (settled.clamped && !held.clamped) || std::ranges::any_of(held.components, [&](std::uint32_t component) {
                             return stepwise(rows, component) && step_of(rows, component, before[component]) != step_of(rows, component, joint[component]);
                         });
    if (engaged) {
        perform(NSHapticFeedbackPatternAlignment);
    }
    if (leveled) {
        perform(NSHapticFeedbackPatternLevelChange);
    }
    held.capture = std::move(settled.capture);
    held.clamped = settled.clamped;
    held.lowering.mark();
}

auto shift_of(const display::List& list, display::Evaluation& evaluation, const Hold& held) -> ON_Xform {
    return held.part
        .transform([&](std::uint32_t part) {
            return ON_Xform{
                placement_of(list, evaluation, part, values_of(list, &display::Value::current)) * placement_of(list, evaluation, part, values_of(list, &display::Value::initial)).Inverse(),
            };
        })
        .value_or(ON_Xform::IdentityTransformation);
}

auto follow_pointer(display::List& list, display::Evaluation& evaluation, Hold& held, const CRhinoViewport& viewport, const Pointer& pointer) -> void {
    const display::Rows& rows = list.rows;
    const std::uint32_t part = *held.part;
    const RasmRhinoPart& row = rows.parts[part];
    const std::optional<const CRhinoDoc&> document = document_of_hold(held);
    const ON_3dPoint point = pointer.snap.transform([&](const CRhinoSnapEvent& event) { return closest(held.settings, event.m_snap___point, viewport); }).value_or(pointer.point);
    const std::optional<std::array<ON_3dVector, 2>> trackball = row.frame_kind == RasmRhinoFrameKindScreen ? std::nullopt : trackball_of(viewport, held.sampled, point);
    const bool geared = row.frame_kind == RasmRhinoFrameKindScreen || row.frame_kind == RasmRhinoFrameKindFacing;
    held.geared = geared ? held.geared + ((point - held.sampled) * gear_of(held, pointer.modifiers)) : point;
    held.sampled = point;
    held.modifiers = pointer.modifiers;
    const std::vector<double> initials = values_of(list, &display::Value::initial);
    const std::vector<double> currents = values_of(list, &display::Value::current);
    const std::vector<std::uint32_t> order = order_of(rows, held.part);
    const std::uint32_t primary = row.step.count != 0U ? row.step.first : order.empty() ? held.components.front() : order.front();
    const std::vector<double> requested = pointer.typed ? [&] {
        std::vector<double> held_values = currents;
        held_values[primary] = *pointer.typed;
        return held_values;
    }()
                                                        : invert(list, evaluation, held, Sample{
                                                                                               .pointer = held.geared,
                                                                                               .start = held.start,
                                                                                               .base = held.settings.base,
                                                                                               .ray = pointer.ray,
                                                                                               .trackball = trackball,
                                                                                           },
                                                                   initials,
                                                                   currents);
    const std::optional<ON_Xform> gauge = gauge_of(viewport, row, evaluation.dpi);
    const std::optional<ON_2dPoint> seen = gauge.transform([&point](const ON_Xform& held_gauge) { return pixel_of(held_gauge, point); });
    Settlement settled{
        .values = currents,
        .capture = pointer.snap.transform([&](const CRhinoSnapEvent& event) { return Capture{.at = point, .name = ON_wString{RhinoApp().OsnapName(event.m_snap_mode)}}; }),
        .clamped = false,
    };
    for (const std::uint32_t component : pointer.typed ? std::vector{primary} : order) {
        const ON_Interval limit = limit_of(list, evaluation, held.part, component);
        const double asked = requested[component];
        const double inside = std::clamp(asked, limit.Min(), limit.Max());
        settled.clamped = settled.clamped || !limit.Includes(asked);
        settled.values[component] = inside;
        if (pointer.typed || pointer.snap || !gauge || !seen) {
            continue;
        }
        const std::optional<Magnet> pulled = attract(list, evaluation, held, component, settled.values, limit, *gauge, *seen, document);
        const auto at = static_cast<std::size_t>(std::ranges::distance(held.components.begin(), std::ranges::lower_bound(held.components, component)));
        settled.values[component] = pulled ? pulled->value : std::clamp(round_to(rows.components[component], held.increments[at], inside), limit.Min(), limit.Max());
        settled.capture =
            pulled.transform([&](const Magnet& magnet) { return Capture{.at = grab_point_of(list, evaluation, held, settled.values), .name = magnet.name}; }).or_else([&] { return settled.capture; });
    }
    std::vector<double> asked = requested;
    if (const RasmRhinoRange pressure = drag_of(rows, held.part)->pressure; pressure.count != 0U && pointer.pressure) {
        settled.values[pressure.first] = value_at(rows.components[pressure.first], std::clamp(*pointer.pressure, 0.0, 1.0));
        asked[pressure.first] = settled.values[pressure.first];
    }
    settle(list, evaluation, held, primary, std::move(asked), std::move(settled));
}

auto pointer_evaluation(display::List& list, const Hold& held, const CRhinoViewport& viewport, const Pointer& pointer) -> std::expected<std::reference_wrapper<display::Evaluation>, Refusal> {
    return require(drag_of(list.rows, held.part).has_value(), Refusal::Declined).and_then([&] { return evaluation_at(list, viewport, pointer.at); });
}

auto require_hold(const display::Rows& rows, const Hold& held, std::uint32_t component) -> std::expected<void, Refusal> {
    return require(std::ranges::binary_search(held.components, component) && !is_locked(rows, component), Refusal::Declined);
}

auto assign(display::List& list, display::Evaluation& evaluation, Hold& held, std::uint32_t component, double value) -> void {
    const ON_Interval limit = limit_of(list, evaluation, held.part, component);
    std::vector<double> requested = values_of(list, &display::Value::current);
    std::vector<double> settled = requested;
    requested[component] = value;
    settled[component] = std::clamp(value, limit.Min(), limit.Max());
    settle(list, evaluation, held, component, std::move(requested), Settlement{.values = std::move(settled), .capture = std::nullopt, .clamped = !limit.Includes(value)});
}

// --- [TEXT]

auto angle_unit_of(const RasmRhinoFormat& format) -> ON::AngleUnitSystem {
    switch (ON_DimStyle::AngleFormatFromUnsigned(format.angle)) {
    case ON_DimStyle::angle_format::DecimalDegrees:
    case ON_DimStyle::angle_format::DegMinSec:
        return ON::AngleUnitSystem::Degrees;
    case ON_DimStyle::angle_format::Radians:
        return ON::AngleUnitSystem::Radians;
    case ON_DimStyle::angle_format::Grads:
        return ON::AngleUnitSystem::Gradians;
    }
    unreachable_enumerator();
}

template <std::invocable<const wchar_t*, int, ON_ParseSettings*, double*> Parser>
auto parse_with(const ON_wString& text, Parser parser) -> std::expected<double, ParseError> {
    ON_ParseSettings results = ON_ParseSettings::FalseSettings;
    double value = ON_UNSET_VALUE;
    const int length = text.Length();
    const int count = length == 0 ? 0 : std::invoke(parser, text.Array(), length, &results, &value);
    return results.ParseDivideByZeroError()                                                               ? std::unexpected{ParseError::DivideByZero}
           : results.ParseOverflowError()                                                                 ? std::unexpected{ParseError::Overflow}
           : results.ParseInvalidExpressionError() || count <= 0 || count != length || !ON_IsValid(value) ? std::unexpected{ParseError::Invalid}
                                                                                                          : std::expected<double, ParseError>{value};
}

auto number_of(const ON_wString& text, const ON_ParseSettings& settings) -> std::expected<double, ParseError> {
    return parse_with(text,
                      [&settings](const wchar_t* characters, int count, ON_ParseSettings* results, double* value) { return ON_ParseNumberExpression(characters, count, settings, results, value); });
}

auto split_of(const display::List& list, const RasmRhinoFormat& format, const ON_wString& text, const ON_ParseSettings& settings) -> std::expected<double, ParseError> {
    const std::span<const RasmRhinoPiece> pieces = display::slice(list.rows.pieces, format.pieces);
    const auto separated = [&] -> std::optional<std::vector<ON_wString>> {
        std::vector<ON_wString> segments;
        int position = 0;
        for (const RasmRhinoPiece& piece : pieces) {
            const ON_wString& separator = display::text_of(list.rows, piece.separator);
            const int found = separator.IsEmpty() ? -1 : text.Find(separator.Array(), static_cast<std::size_t>(position));
            if (found < 0) {
                return std::nullopt;
            }
            segments.push_back(text.SubString(position, found - position));
            position = found + separator.Length();
        }
        segments.push_back(text.SubString(position));
        return segments;
    }();
    if (!separated) {
        return number_of(text, settings);
    }
    return std::ranges::fold_left(*separated,
                                  std::expected<std::vector<double>, ParseError>{std::vector<double>{}},
                                  [&settings](std::expected<std::vector<double>, ParseError> numbers, const ON_wString& segment) {
                                      return std::move(numbers).and_then([&](std::vector<double> held) {
                                          return number_of(segment, settings).transform([&held](double part) {
                                              held.push_back(part);
                                              return std::move(held);
                                          });
                                      });
                                  })
        .and_then([&pieces, &text](std::vector<double> numbers) -> std::expected<double, ParseError> {
            const bool negative = text[0] == static_cast<wchar_t>(ON_UnicodeCodePoint::ON_HyphenMinus);
            const double magnitude = std::ranges::fold_left(std::views::zip(pieces, numbers | std::views::drop(1)), std::fabs(numbers.front()), [](double held, const auto& pair) {
                const auto& [piece, part] = pair;
                return (held * piece.radix) + part;
            });
            return std::ranges::all_of(numbers | std::views::drop(1), [](double part) { return part >= 0.0; }) ? std::expected<double, ParseError>{negative ? -magnitude : magnitude}
                                                                                                               : std::unexpected{ParseError::Invalid};
        });
}

auto item_of(const display::List& list, const RasmRhinoFormat& format, const ON_wString& text) -> std::expected<double, ParseError> {
    const std::span<const RasmRhinoRange> items = display::slice(list.rows.texts, format.items);
    const auto found = std::ranges::find_if(items, [&](RasmRhinoRange item) { return ON_wString::EqualOrdinal(display::text_of(list.rows, item), text, true); });
    return found == items.end() ? std::unexpected{ParseError::Invalid} : std::expected<double, ParseError>{static_cast<double>(std::ranges::distance(items.begin(), found))};
}

}

// --- [VALUES]

auto press(const std::shared_ptr<display::List>& list, std::uint32_t part, const CRhinoViewport& viewport, const Pointer& pointer, std::uint32_t document) -> std::expected<Hold, Refusal> {
    display::List& held = *list;
    const display::Rows& rows = held.rows;
    const RasmRhinoPart& row = rows.parts[part];
    const std::vector<std::uint32_t> components = writes_of(rows, part);
    return require(!has_flag(row.flags, RasmRhinoPartFlagBitsDisabled) && !has_flag(rows.presence, RasmRhinoPresenceFlagBitsDisabled)
                       && std::ranges::any_of(components, [&rows](std::uint32_t component) { return !is_locked(rows, component); }),
                   Refusal::Declined)
        .and_then([&] { return evaluation_at(held, viewport, pointer.at); })
        .and_then([&](display::Evaluation& evaluation) {
            const std::vector<double> currents = values_of(held, &display::Value::current);
            const ON_Xform motions = outer_of(held, evaluation, part, currents);
            const ON_Xform outer = motions * display::framing_of(held, evaluation, part, display::Source::Current);
            return settings_of(held, evaluation, part, outer, motions, pointer.point, document).transform([&](Settings settings) {
                std::vector<double> increments = increments_of(held, evaluation, part, components, gauge_of(viewport, row, evaluation.dpi));
                display::hold(held);
                display::enter(held,
                               display::Interaction{
                                   .hovered = held.interaction.hovered,
                                   .pressed = display::Press{.part = part, .faulted = false},
                                   .focused = held.interaction.focused,
                                   .modifiers = pointer.modifiers,
                               },
                               pointer.at);
                return Hold{
                    .settings = std::move(settings),
                    .lowering = Lowering{list},
                    .outer = outer,
                    .components = components,
                    .carried = {},
                    .increments = std::move(increments),
                    .capture = std::nullopt,
                    .start = pointer.point,
                    .sampled = pointer.point,
                    .geared = pointer.point,
                    .gears = gears_of(),
                    .part = part,
                    .document = document,
                    .modifiers = pointer.modifiers,
                    .clamped = false,
                };
            });
        });
}

auto press(const std::shared_ptr<display::List>& list, std::span<const std::uint32_t> components, std::uint32_t document) -> std::expected<Hold, Refusal> {
    display::List& held = *list;
    const display::Rows& rows = held.rows;
    return require(std::ranges::all_of(components, [&rows](std::uint32_t component) { return component < rows.components.size(); }), Refusal::OutOfRange)
        .and_then([&] { return require(std::ranges::any_of(components, [&rows](std::uint32_t component) { return !is_locked(rows, component); }), Refusal::Declined); })
        .transform([&] {
            std::vector<std::uint32_t> sorted = components | std::ranges::to<std::vector>();
            std::ranges::sort(sorted);
            const auto [repeated, tail] = std::ranges::unique(sorted);
            sorted.erase(repeated, tail);
            std::vector<double> increments = sorted | std::views::transform([&rows](std::uint32_t component) { return rows.components[component].increment; }) | std::ranges::to<std::vector>();
            display::hold(held);
            return Hold{
                .settings =
                    Settings{
                        .constraint = std::monostate{},
                        .base = std::nullopt,
                        .base_object = std::nullopt,
                        .distance = std::nullopt,
                        .snap_points = {},
                        .construction_points = {},
                        .previews = {},
                        .flags = 0U,
                        .elevator = 0,
                    },
                .lowering = Lowering{list},
                .outer = ON_Xform::IdentityTransformation,
                .components = std::move(sorted),
                .carried = {},
                .increments = std::move(increments),
                .capture = std::nullopt,
                .start = ON_3dPoint::Origin,
                .sampled = ON_3dPoint::Origin,
                .geared = ON_3dPoint::Origin,
                .gears = gears_of(),
                .part = std::nullopt,
                .document = document,
                .modifiers = 0U,
                .clamped = false,
            };
        });
}

auto move(display::List& list, Hold& held, const CRhinoViewport& viewport, const Pointer& pointer) -> void {
    if (const std::expected<std::reference_wrapper<display::Evaluation>, Refusal> evaluation = pointer_evaluation(list, held, viewport, pointer)) {
        follow_pointer(list, *evaluation, held, viewport, pointer);
    }
}

auto apply_move(display::List& list, Hold& held, const CRhinoViewport& viewport, const Pointer& pointer) -> std::expected<ON_Xform, Refusal> {
    return pointer_evaluation(list, held, viewport, pointer).transform([&](display::Evaluation& evaluation) {
        follow_pointer(list, evaluation, held, viewport, pointer);
        return shift_of(list, evaluation, held);
    });
}

auto move(display::List& list, Hold& held, std::uint32_t component, double value, display::Clock::time_point now) -> void {
    if (require_hold(list.rows, held, component)) {
        assign(list, display::viewless(list, now), held, component, value);
    }
}

auto apply_move(display::List& list, Hold& held, std::uint32_t component, double value, display::Clock::time_point now) -> std::expected<ON_Xform, Refusal> {
    return require_hold(list.rows, held, component).transform([&] {
        display::Evaluation& evaluation = display::viewless(list, now);
        assign(list, evaluation, held, component, value);
        return shift_of(list, evaluation, held);
    });
}

auto step_value(const display::List& list, std::uint32_t component, double value, double steps) -> double {
    const RasmRhinoComponent& row = list.rows.components[component];
    const ON_Interval range = ascending(range_of(row));
    const double moved = logarithmic(row) ? value * std::pow((row.range.t0 + row.increment) / row.range.t0, steps) : value + (steps * row.increment);
    return std::clamp(round_to(row, row.increment, moved), range.Min(), range.Max());
}

auto increments_across(const display::List& list, std::uint32_t component) -> double {
    const RasmRhinoComponent& row = list.rows.components[component];
    const ON_Interval soft{row.soft.t0, row.soft.t1};
    const ON_Interval shown = ascending(soft.IsIncreasing() || soft.IsDecreasing() ? soft : range_of(row));
    const double across = logarithmic(row) ? std::log(shown.Max() / shown.Min()) / std::log((row.range.t0 + row.increment) / row.range.t0) : shown.Length() / row.increment;
    return std::isfinite(across) && across > 0.0 ? across : 0.0;
}

auto rest_of(const display::List& list, std::uint32_t component) -> std::optional<double> {
    const std::span<const RasmRhinoScalar> rest = display::slice(list.rows.scalars, list.rows.components[component].rest);
    return rest.empty() ? std::nullopt : std::optional{rest.front().constant};
}

// --- [TEXT]

auto parse(const display::List& list, const RasmRhinoFormat& format, const ON_wString& text, std::optional<const CRhinoDoc&> document) -> std::expected<double, ParseError> {
    const ON_UnitSystem& units = document ? document->Properties().ModelUnitsAndTolerances().m_unit_system : ON_3dmUnitsAndTolerances::Millimeters.m_unit_system;
    const ON_ParseSettings settings{units, angle_unit_of(format), RhinoApp().AppSettings().AppearanceSettings().m_language_identifier};
    ON_wString trimmed{text};
    trimmed.TrimLeftAndRight();
    switch (format.kind) {
    case RasmRhinoFormatKindLength:
        return format.dimension > 1 ? number_of(trimmed, settings) : parse_with(trimmed, [&](const wchar_t* characters, int count, ON_ParseSettings* results, double* value) {
            return ON_ParseLengthExpression(characters, count, settings, units, value, results, nullptr);
        });
    case RasmRhinoFormatKindAngle:
        return parse_with(trimmed, [&settings](const wchar_t* characters, int count, ON_ParseSettings* results, double* value) {
            return ON_ParseAngleExpression(characters, count, settings, ON::AngleUnitSystem::Radians, value, results, nullptr);
        });
    case RasmRhinoFormatKindNumber: {
        const ON_wString& suffix = display::text_of(list.rows, format.suffix);
        ON_wString bare{trimmed};
        if (!suffix.IsEmpty() && bare.Length() >= suffix.Length() && ON_wString::EqualOrdinal(bare.Right(suffix.Length()), suffix, false)) {
            bare = bare.Left(bare.Length() - suffix.Length());
            bare.TrimRight();
        }
        return number_of(bare, settings).transform([&format](double number) { return number / format.factor; });
    }
    case RasmRhinoFormatKindSplit:
        return split_of(list, format, trimmed, settings);
    case RasmRhinoFormatKindItem:
        return item_of(list, format, trimmed);
    }
    unreachable_enumerator();
}

auto typed_value(const RasmRhinoFormat& format, double number) -> double {
    switch (format.kind) {
    case RasmRhinoFormatKindAngle:
        return number * ON::AngleUnitScale(angle_unit_of(format), ON::AngleUnitSystem::Radians);
    case RasmRhinoFormatKindNumber:
        return number / format.factor;
    case RasmRhinoFormatKindLength:
    case RasmRhinoFormatKindSplit:
    case RasmRhinoFormatKindItem:
        return number;
    }
    unreachable_enumerator();
}

}
