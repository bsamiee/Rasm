#import <AppKit/NSEvent.h>
#import <AppKit/NSHapticFeedback.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_map>
#include <functional>
#include <iterator>
#include <memory>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/display/lists.h"
#include "rhino/display/lists.hpp"
#include "rhino/input/drags.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::input {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::size_t coordinates = 3U;

constexpr std::array<std::array<GUMBALL_MODE, 1U << coordinates>, 3> gumball_modes{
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

struct Open {};

struct Normal {
    ON_3dVector vector;
};

struct Direction {
    ON_3dVector vector;
};

using Freedom = std::variant<Open, Normal, Direction>;

struct Frame {
    ON_Plane plane;
    std::array<ON_3dVector, coordinates> directions;
    std::array<std::size_t, coordinates> slots;
    std::size_t count;

    auto axes() const [[clang::lifetimebound]] -> std::span<const std::size_t> { return std::span{slots}.first(count); }
};

struct Pull {
    double value;
    double distance;
    std::optional<std::uint32_t> ruler;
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
    std::span<double> next;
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

template <typename Element>
auto drag_slice(const display::Rows& rows, std::optional<std::uint32_t> part, const std::vector<Element>& pool [[clang::lifetimebound]], RasmRhinoRange RasmRhinoDrag::* range)
    -> std::span<const Element> {
    return drag_of(rows, part).transform([&pool, range](const RasmRhinoDrag& drag) { return display::slice(pool, drag.*range); }).value_or(std::span<const Element>{});
}

auto values_of(const display::List& list, double display::Value::* field) -> std::vector<double> { return list.values | std::views::transform(field) | std::ranges::to<std::vector>(); }

auto currents_of(const display::List& list, const display::List& base, const Hold& held) -> std::vector<double> {
    std::vector<double> currents = values_of(base, &display::Value::current);
    for (const std::uint32_t component : std::array{std::span{held.increments.keys()}, std::span{held.carried}} | std::views::join) {
        currents[component] = list.values[component].current;
    }
    return currents;
}

auto points_of(const display::List& list, display::Evaluation& evaluation, std::uint32_t part, RasmRhinoRange places, const ON_Xform& outer) -> std::vector<ON_3dPoint> {
    const ON_3dPointArray placed = display::places_of(list, evaluation, part, places, display::Source::Current);
    return placed | std::views::transform([&outer](const ON_3dPoint& point) { return outer * point; }) | std::ranges::to<std::vector>();
}

auto rulers_of(const display::Rows& rows [[clang::lifetimebound]], std::optional<std::uint32_t> part, std::uint32_t component) {
    return drag_slice(rows, part, rows.motions, &RasmRhinoDrag::motions)
           | std::views::filter([component](const RasmRhinoMotion& motion) { return motion.kind == RasmRhinoMotionKindAlong && display::contains(motion.components, component); })
           | std::views::transform([&rows](const RasmRhinoMotion& motion) {
                 return std::views::indices(static_cast<std::uint32_t>(rows.primitives.size())) | std::views::filter([&rows, rail = motion.rail](std::uint32_t primitive) {
                            return rows.primitives[primitive].kind == RasmRhinoPrimitiveKindRuler && rows.primitives[primitive].data.ruler.rail == rail;
                        });
             })
           | std::views::join;
}

// --- [MAPS]

auto frame_of(const display::List& list, display::Evaluation& evaluation, std::uint32_t part, const RasmRhinoMotion& motion) -> std::optional<Frame> {
    if (display::moves_plane(motion)) {
        return std::nullopt;
    }
    const ON_Plane plane = display::frame_at(list, evaluation, part, motion.plane, motion.origin, display::Source::Current);
    std::optional<Frame> frame{Frame{.plane = plane, .directions = {plane.xaxis, plane.yaxis, plane.zaxis}, .slots = {}, .count = static_cast<std::size_t>(std::popcount(motion.axes))}};
    std::ranges::copy(std::views::indices(coordinates) | std::views::filter([mask = motion.axes](std::size_t axis) { return (mask & (1U << axis)) != 0U; }), frame->slots.begin());
    return frame;
}

template <std::ranges::input_range Motions>
auto product_of(const display::List& list, display::Evaluation& evaluation, std::uint32_t part, Motions&& motions, std::span<const double> values) -> ON_Xform {
    return std::ranges::fold_left(std::forward<Motions>(motions), ON_Xform::IdentityTransformation, [&](const ON_Xform& product, const RasmRhinoMotion& motion) {
        return ON_Xform{product * display::motion_of(list, evaluation, part, motion, display::slice(values, motion.components))};
    });
}

auto placement_of(const display::List& list, display::Evaluation& evaluation, std::uint32_t part, std::span<const double> values) -> ON_Xform {
    return product_of(list, evaluation, part, display::slice(list.rows.motions, list.rows.parts[part].motions), values);
}

auto outer_of(const display::List& list, display::Evaluation& evaluation, std::uint32_t part, std::span<const double> values) -> ON_Xform {
    const display::Rows& rows = list.rows;
    return product_of(list,
                      evaluation,
                      part,
                      display::slice(rows.motions, rows.parts[part].motions) | std::views::filter([&](const RasmRhinoMotion& motion) {
                          return std::ranges::none_of(drag_slice(rows, part, rows.motions, &RasmRhinoDrag::motions), [&](const RasmRhinoMotion& held) { return display::same(rows, motion, held); })
                                 && std::ranges::none_of(display::indices_of(motion.components),
                                                         [&](std::uint32_t component) { return std::ranges::binary_search(rows.facts[part].writes, component); });
                      }),
                      values);
}

// --- [CONSTRAINTS]

auto transform_constraint(Constraint constraint, const ON_Xform& outer) -> std::expected<Constraint, Refusal> {
    return outer.IsIdentity() ? std::expected<Constraint, Refusal>{std::move(constraint)}
                              : std::move(constraint)
                                    .visit<std::expected<Constraint, Refusal>>(Overloaded{
                                        [&outer]<typename Shape>(Shape shape) -> std::expected<Constraint, Refusal> {
                                            return shape.Transform(outer) ? std::expected<Constraint, Refusal>{std::move(shape)} : std::unexpected{Refusal::Invalid};
                                        },
                                        [](std::monostate held) { return Constraint{held}; },
                                        [&outer](ON_Cylinder cylinder) -> std::expected<Constraint, Refusal> {
                                            const double stretch = (outer * cylinder.circle.plane.zaxis).Length();
                                            cylinder.height[0] *= stretch;
                                            cylinder.height[1] *= stretch;
                                            return cylinder.circle.Transform(outer) ? std::expected<Constraint, Refusal>{cylinder} : std::unexpected{Refusal::Invalid};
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
                                                                                                : std::unexpected{Refusal::Invalid};
                                            });
                                        },
                                        [](ConstructionPlane held) { return Constraint{held}; },
                                        [](TargetPlane held) { return Constraint{held}; },
                                        [&outer](VirtualPlane held) -> std::expected<Constraint, Refusal> {
                                            return held.plane.Transform(outer) ? std::expected<Constraint, Refusal>{held} : std::unexpected{Refusal::Invalid};
                                        },
                                    });
}

auto rail_of(const display::List& list, display::Evaluation& evaluation, std::uint32_t part, const RasmRhinoRail& rail) -> std::shared_ptr<const ON_Curve> {
    return rail.places.count != 0U ? std::shared_ptr<const ON_Curve>{display::curve_of(list, evaluation, part, rail.places, rail.degree, 0U, display::Source::Current)}
                                   : list.rows.geometries[rail.geometry].visit(Overloaded{
                                         [](const std::shared_ptr<const ON_Curve>& curve) { return curve; },
                                         [](const auto&) -> std::shared_ptr<const ON_Curve> { verbose_abort("rail geometry decoded as a curve holds another class"); },
                                     });
}

auto freedom_of(const display::List& list, display::Evaluation& evaluation, std::uint32_t part, const RasmRhinoMotion& motion, const ON_3dPoint& handle) -> Freedom {
    const std::optional<Frame> frame = frame_of(list, evaluation, part, motion);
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
    case RasmRhinoMotionKindTranslate:
        return spanned();
    case RasmRhinoMotionKindRotate:
        return axes.size() == 1U ? Freedom{Normal{frame->directions[axes[0]]}} : Freedom{Open{}};
    case RasmRhinoMotionKindScale:
        return motion.components.count != 1U || axes.size() <= 1U ? spanned() : handle.DistanceTo(origin) <= ON_ZERO_TOLERANCE ? Freedom{Open{}} : Freedom{Direction{handle - origin}};
    case RasmRhinoMotionKindAlong: {
        const std::shared_ptr<const ON_Curve> rail = rail_of(list, evaluation, part, list.rows.rails[motion.rail]);
        ON_Plane flat;
        return rail && rail->IsPlanar(&flat) ? Freedom{Normal{flat.zaxis}} : Freedom{Open{}};
    }
    }
    unreachable_enumerator();
}

auto motion_constraint_of(const display::List& list, display::Evaluation& evaluation, std::uint32_t part, const RasmRhinoMotion& motion, const ON_3dPoint& handle) -> Constraint {
    const std::optional<Frame> frame = frame_of(list, evaluation, part, motion);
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
    case RasmRhinoMotionKindTranslate:
        return spanned(handle);
    case RasmRhinoMotionKindRotate: {
        if (axes.size() != 1U) {
            return std::monostate{};
        }
        const ON_3dVector& axis = frame->directions[axes[0]];
        const ON_3dPoint center = ON_Line{origin, origin + axis}.ClosestPointTo(handle);
        const double radius = center.DistanceTo(handle);
        return radius > ON_ZERO_TOLERANCE ? Constraint{ON_Circle{ON_Plane{center, axis}, radius}} : Constraint{ON_Plane{origin, axis}};
    }
    case RasmRhinoMotionKindScale:
        return motion.components.count == 1U && axes.size() > 1U ? (handle.DistanceTo(origin) > ON_ZERO_TOLERANCE ? Constraint{ON_Line{origin, handle}} : Constraint{std::monostate{}})
                                                                 : spanned(origin);
    case RasmRhinoMotionKindAlong: {
        std::shared_ptr<const ON_Curve> rail = rail_of(list, evaluation, part, list.rows.rails[motion.rail]);
        return rail ? Constraint{Geometric{.geometry = std::move(rail), .offset = 0.0, .wire_density = -1, .face = -1}} : Constraint{std::monostate{}};
    }
    }
    unreachable_enumerator();
}

auto shape_of(const display::List& list, display::Evaluation& evaluation, std::uint32_t part, std::span<const RasmRhinoMotion> motions, const ON_3dPoint& handle) -> Constraint {
    if (motions.size() <= 1U) {
        return motions.empty() ? Constraint{std::monostate{}} : motion_constraint_of(list, evaluation, part, motions.front(), handle);
    }
    const auto freedom = [&](const RasmRhinoMotion& motion) { return freedom_of(list, evaluation, part, motion, handle); };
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
                        .previews = display::slice(rows.objects, drag.previews) | std::views::transform([document](const ON_UUID& id) {
                                        const CRhinoObject* const object = CRhinoObject::FromId(document, id);
                                        return object == nullptr ? std::optional<CRhinoObjRef>{} : std::optional{CRhinoObjRef{object}};
                                    })
                                    | std::views::join | std::ranges::to<std::vector>(),
                        .flags = drag.flags,
                        .elevator = drag.elevator,
                    };
                },
                drag_constraint_of(list, evaluation, part, drag, outer, motions, start),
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
                        return require(curve->GetClosestPoint(point, &parameter), Refusal::Missing).transform([&] { return curve->PointAt(parameter); });
                    },
                    [&point](const std::shared_ptr<const ON_Surface>& surface) {
                        ON_2dPoint uv = ON_2dPoint::Origin;
                        return require(surface->GetClosestPoint(point, &uv.x, &uv.y), Refusal::Missing).transform([&] { return surface->PointAt(uv.x, uv.y); });
                    },
                    [&](const std::shared_ptr<const ON_Brep>& brep) {
                        ON_2dPoint uv = ON_2dPoint::Origin;
                        ON_COMPONENT_INDEX component;
                        ON_3dPoint found = point;
                        const ON_BrepFace* const face = brep->Face(geometric.face);
                        return face != nullptr ? require(RhinoBrepFaceClosestPoint(*face, point, &uv.x, &uv.y), Refusal::Missing).transform([&] { return face->PointAt(uv.x, uv.y); })
                                               : require(RhinoBrepClosestPoint(*brep, point, &component, &uv.x, &uv.y, &found), Refusal::Missing).transform([&] { return found; });
                    },
                    [&](const std::shared_ptr<const ON_Mesh>& mesh) {
                        ON_MESH_POINT found;
                        ON_3dVector normal = ON_3dVector::ZeroVector;
                        return require(mesh->GetClosestPoint(point, &found), Refusal::Missing).transform([&] {
                            return lifted(found.m_P,
                                          found.m_face_index >= 0 && mesh->m_F[found.m_face_index].ComputeFaceNormal(ON_3dPointListRef{mesh.get()}, normal) ? normal : ON_3dVector::ZeroVector);
                        });
                    },
                    [&](const std::shared_ptr<const ON_SubD>& subd) {
                        ON_SubDComponentParameter at;
                        ON_3dPoint found;
                        ON_SurfaceValues values;
                        return require(subd->GetClosestPoint(point, at, found), Refusal::Missing).transform([&] {
                            return lifted(found, subd->EvaluateSurface(at, 1U, values) ? ON_CrossProduct(values.Derivative(1U, 0U), values.Derivative(0U, 1U)) : ON_3dVector::ZeroVector);
                        });
                    },
                    [](const auto&) -> std::expected<ON_3dPoint, Refusal> { return std::unexpected{Refusal::Unsupported}; },
                })
                .value_or(point);
        },
        [&](ConstructionPlane) {
            const ON_Plane& plane = viewport.ConstructionPlane().m_plane;
            return ON_Plane{has_flag(settings.flags, RasmRhinoDragFlagBitsThroughBase) ? settings.base.value_or(plane.origin) : plane.origin, plane.xaxis, plane.yaxis}.ClosestPointTo(point);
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

auto gauge_of(const RasmRhinoPart& part, const display::Evaluation& evaluation [[clang::lifetimebound]]) -> const ON_Xform& {
    return part.frame_kind == RasmRhinoFrameKindScreen ? ON_Xform::IdentityTransformation : evaluation.screen;
}

// --- [INCREMENTS]

auto increment_of(const display::List& list, display::Evaluation& evaluation, std::uint32_t part, std::uint32_t component, const ON_Xform& gauge) -> double {
    const display::Rows& rows = list.rows;
    const RasmRhinoComponent& row = rows.components[component];
    if (!has_flag(row.flags, RasmRhinoComponentFlagBitsAdaptive)) {
        return row.increment;
    }
    const double value = list.values[component].current;
    for (const std::uint32_t primitive : rulers_of(rows, part, component)) {
        const std::uint32_t owner = rows.owners[primitive];
        const RasmRhinoRuler& ruler = rows.primitives[primitive].data.ruler;
        const ON_Xform placed = gauge * evaluation.placements[owner].sized;
        for (const RasmRhinoGraduation& graduation : display::slice(rows.graduations, ruler.graduations) | std::views::filter([](const RasmRhinoGraduation& held) { return held.marks.count == 0U; })) {
            const double tick = graduation.step / static_cast<double>(std::max(graduation.divisions, 1U));
            std::array<ON_3dPoint, 2> points{};
            std::array<ON_3dVector, 2> tangents{};
            display::sample(list, evaluation, owner, rows.rails[ruler.rail], std::array{value, value + tick}, points, tangents);
            if (points[0].IsValid() && points[1].IsValid() && ON_2dPoint{placed * points[0]}.DistanceTo(ON_2dPoint{placed * points[1]}) >= 1.0) {
                return tick;
            }
        }
    }
    return row.increment;
}

// --- [INVERSES]

auto position_of(const SolveContext& solving, std::size_t index, double value) -> double {
    return display::motion_value_of(solving.list, solving.evaluation, solving.part, solving.motion, index, value, display::Source::Current);
}

auto value_of(const SolveContext& solving, std::size_t index, double placed) -> double {
    const display::List& list = solving.list;
    const RasmRhinoMotion& motion = solving.motion;
    const std::span<const RasmRhinoScalar> spans = display::slice(list.rows.scalars, motion.spans);
    if (spans.empty()) {
        return placed;
    }
    const RasmRhinoComponent& component = list.rows.components[motion.components.first + index];
    const ON_Interval reach{display::evaluate(list, solving.evaluation, solving.part, spans[2U * index]), display::evaluate(list, solving.evaluation, solving.part, spans[(2U * index) + 1U])};
    return std::isnormal(reach.Length())
               ? display::value_at(std::bit_cast<ON_Interval>(component.range), has_flag(component.flags, RasmRhinoComponentFlagBitsLogarithmic), reach.NormalizedParameterAt(placed))
                     .value_or(solving.current[index])
               : solving.current[index];
}

template <std::invocable<std::size_t, std::size_t> Solve>
auto solve_axes(const SolveContext& solving, const Frame& frame, Solve solve) -> void {
    std::ranges::transform(std::views::indices(frame.count), frame.axes(), solving.next.begin(), solve);
}

auto along_of(const SolveContext& solving) -> std::optional<double> {
    const display::List& list = solving.list;
    display::Evaluation& evaluation = solving.evaluation;
    const RasmRhinoRail& rail = list.rows.rails[solving.motion.get().rail];
    const std::shared_ptr<const ON_Curve> curve = rail_of(list, evaluation, solving.part, rail);
    double parameter = 0.0;
    if (!curve || !curve->GetClosestPoint(solving.pointer, &parameter)) {
        return std::nullopt;
    }
    const ON_Interval domain = curve->Domain();
    const ON_Interval head{domain.Min(), parameter};
    double whole = 0.0;
    double reached = 0.0;
    const ON_Interval scale{display::evaluate(list, evaluation, solving.part, rail.from), display::evaluate(list, evaluation, solving.part, rail.to)};
    const bool logarithmic = has_flag(rail.flags, RasmRhinoRailFlagBitsLogarithmic);
    return (!has_flag(rail.flags, RasmRhinoRailFlagBitsByLength) ? std::optional{domain.NormalizedParameterAt(parameter)}
            : !curve->GetLength(&whole) || !std::isnormal(whole) ? std::nullopt
            : head.Length() <= 0.0                               ? std::optional{0.0}
            : curve->GetLength(&reached, 1.0e-8, &head)          ? std::optional{reached / whole}
                                                                 : std::nullopt)
        .and_then(
            [&](double along) { return display::value_at(scale, logarithmic, curve->IsClosed() ? along + std::round(display::fraction_of(scale, logarithmic, solving.current[0]) - along) : along); });
}

auto solve_rotation(const SolveContext& solving, const Frame& frame, const std::optional<std::array<ON_3dVector, 2>>& trackball, const ON_Xform& carried) -> void {
    const display::List& list = solving.list;
    display::Evaluation& evaluation = solving.evaluation;
    const RasmRhinoMotion& motion = solving.motion;
    const ON_3dPoint& origin = frame.plane.origin;
    if (frame.count == 1U) {
        const ON_3dVector& axis = frame.directions[frame.slots[0]];
        const auto projected = [&axis, &origin](const ON_3dPoint& point) {
            const ON_3dVector offset = point - origin;
            return offset - ((offset * axis) * axis);
        };
        const ON_3dVector from = projected(display::motion_of(list, evaluation, solving.part, motion, solving.current)
                                           * display::motion_of(list, evaluation, solving.part, motion, solving.initial).Inverse() * solving.start);
        const ON_3dVector to = projected(solving.pointer);
        if (!from.IsTiny() && !to.IsTiny()) {
            solving.next[0] = value_of(solving, 0U, position_of(solving, 0U, solving.current[0]) + std::atan2(ON_CrossProduct(from, to) * axis, from * to));
        }
        return;
    }
    if (!trackball) {
        return;
    }
    ON_Xform rolled;
    rolled.Rotation(carried * (*trackball)[0], carried * (*trackball)[1], origin);
    const ON_Xform basis = ON_Xform::RotationTransformation(ON_Plane::World_xy, frame.plane);
    ON_3dVector translation;
    ON_Xform rotation;
    double yaw = 0.0;
    double pitch = 0.0;
    double roll = 0.0;
    if ((basis.Inverse() * rolled * display::motion_of(list, evaluation, solving.part, motion, solving.current) * basis).Inverse().DecomposeRigid(translation, rotation) != 0
        && rotation.GetYawPitchRoll(yaw, pitch, roll)) {
        solve_axes(solving, frame, [&](std::size_t index, std::size_t axis) {
            const double reference = position_of(solving, index, solving.current[index]);
            return value_of(solving, index, reference - std::remainder(reference - std::array{-roll, -pitch, -yaw}[axis], 2.0 * std::numbers::pi));
        });
    }
}

auto solve_motion(const SolveContext& solving, const Sample& sample, const Carry& carry) -> void {
    const RasmRhinoMotion& motion = solving.motion;
    const std::optional<Frame> frame = frame_of(solving.list, solving.evaluation, solving.part, motion);
    if (!frame) {
        const GUMBALL_MODE mode = gumball_modes[std::to_underlying(motion.kind)][motion.axes];
        const ON_Plane before = display::plane_at([initial = solving.initial](std::size_t index) { return initial[index]; });
        CRhinoGumballFrame gumball;
        CRhinoGumballFrame dragged;
        ON_Line ray = sample.ray;
        ON_3dPoint target = solving.pointer;
        ON_Line line;
        ON_Xform xform;
        ON_Plane after = before;
        if (mode != gb_mode_nothing && ray.Transform(carry.pointer) && gumball.SetFromPlane(before)
            && gumball.DragTo(mode, CRhinoGumballDragSettings{}, solving.start, gumball.GetDragToPoint(mode, solving.pointer, ray, target) ? target : solving.pointer, dragged, line)
            && CRhinoGumballFrame::GetXform(gumball, dragged, 0, xform) && after.Transform(xform)) {
            std::ranges::copy(std::array{after.origin.x, after.origin.y, after.origin.z, after.xaxis.x, after.xaxis.y, after.xaxis.z, after.yaxis.x, after.yaxis.y, after.yaxis.z},
                              solving.next.begin());
        }
        return;
    }
    switch (motion.kind) {
    case RasmRhinoMotionKindTranslate: {
        const std::optional<ON_3dPoint> base = sample.base.transform([&carry](const ON_3dPoint& point) { return carry.start * point; });
        solve_axes(solving, *frame, [&](std::size_t index, std::size_t axis) {
            const ON_3dVector& direction = frame->directions[axis];
            return value_of(solving, index, base ? (solving.pointer - *base) * direction : position_of(solving, index, solving.initial[index]) + ((solving.pointer - solving.start) * direction));
        });
        return;
    }
    case RasmRhinoMotionKindRotate:
        solve_rotation(solving, *frame, sample.trackball, carry.pointer);
        return;
    case RasmRhinoMotionKindScale: {
        const ON_3dPoint& origin = frame->plane.origin;
        const auto scaled = [&solving](std::size_t index, const ON_Line& line) {
            double at_pointer = 0.0;
            double at_start = 0.0;
            return line.ClosestPointTo(solving.pointer, &at_pointer) && line.ClosestPointTo(solving.start, &at_start) && std::fabs(at_start) > ON_ZERO_TOLERANCE
                       ? value_of(solving, index, position_of(solving, index, solving.initial[index]) * (at_pointer / at_start))
                       : solving.current[index];
        };
        if (solving.current.size() == 1U && frame->count > 1U) {
            solving.next[0] = solving.start.DistanceTo(origin) > ON_ZERO_TOLERANCE ? scaled(0U, ON_Line{origin, solving.start}) : solving.current[0];
            return;
        }
        solve_axes(solving, *frame, [&](std::size_t index, std::size_t axis) { return scaled(index, ON_Line{origin, origin + frame->directions[axis]}); });
        return;
    }
    case RasmRhinoMotionKindAlong:
        solving.next[0] = along_of(solving).value_or(solving.current[0]);
        return;
    }
    unreachable_enumerator();
}

auto invert(const display::List& list, display::Evaluation& evaluation, const Hold& held, const Sample& sample, std::span<const double> initials, std::span<const double> currents)
    -> std::vector<double> {
    const std::uint32_t part = *held.part;
    std::vector<double> requested = currents | std::ranges::to<std::vector>();
    const ON_Xform into = outer_of(list, evaluation, part, currents).Inverse();
    Carry carry{.pointer = into, .start = into};
    for (const RasmRhinoMotion& motion : drag_slice(list.rows, held.part, list.rows.motions, &RasmRhinoDrag::motions)) {
        const SolveContext solving{
            .list = list,
            .evaluation = evaluation,
            .motion = motion,
            .initial = display::slice(initials, motion.components),
            .current = display::slice(currents, motion.components),
            .next = display::slice(requested, motion.components),
            .pointer = carry.pointer * sample.pointer,
            .start = carry.start * sample.start,
            .part = part,
        };
        solve_motion(solving, sample, carry);
        carry = Carry{
            .pointer = display::motion_of(list, evaluation, part, motion, solving.next).Inverse() * carry.pointer,
            .start = display::motion_of(list, evaluation, part, motion, solving.initial).Inverse() * carry.start,
        };
    }
    return requested;
}

// --- [LIMITS]

auto limit_of(const display::List& list, display::Evaluation& evaluation, const Hold& held, std::uint32_t component) -> ON_Interval {
    const display::Rows& rows = list.rows;
    const std::span<const RasmRhinoScalar> limits = drag_slice(rows, held.part, rows.scalars, &RasmRhinoDrag::limits);
    const auto pair = static_cast<std::size_t>(std::ranges::distance(held.order.begin(), std::ranges::find(held.order, component)));
    return pair < held.order.size() && limits.size() >= (2U * pair) + 2U
               ? ON_Interval{display::evaluate(list, evaluation, *held.part, limits[2U * pair]), display::evaluate(list, evaluation, *held.part, limits[(2U * pair) + 1U])}
               : std::bit_cast<ON_Interval>(rows.components[component].range);
}

auto round_to(const RasmRhinoComponent& component, double increment, double value) -> double {
    const double ratio = (component.range.t0 + increment) / component.range.t0;
    return !(increment > 0.0) || !std::isfinite(increment) ? value
           : has_flag(component.flags, RasmRhinoComponentFlagBitsLogarithmic)
               ? (std::isnormal(std::log(ratio)) && component.origin > 0.0 && value > 0.0 ? component.origin * std::pow(ratio, std::round(std::log(value / component.origin) / std::log(ratio)))
                                                                                          : value)
               : component.origin + (std::round((value - component.origin) / increment) * increment);
}

// --- [MAGNETS]

auto ruler_label(const display::List& list, display::Evaluation& evaluation, std::uint32_t primitive, double value, std::optional<const CRhinoDoc&> document) -> std::optional<ON_wString> {
    const display::Rows& rows = list.rows;
    const std::uint32_t owner = rows.owners[primitive];
    const RasmRhinoRuler& ruler = rows.primitives[primitive].data.ruler;
    for (const RasmRhinoGraduation& graduation : display::slice(rows.graduations, ruler.graduations) | std::views::reverse) {
        const std::span<const RasmRhinoScalar> marks = display::slice(rows.scalars, graduation.marks);
        const auto marked = std::ranges::find_if(marks, [&](const RasmRhinoScalar& mark) { return display::equal(display::evaluate(list, evaluation, owner, mark), value); });
        const std::optional<double> tick = !marks.empty() ? (marked == marks.end() ? std::nullopt : std::optional{static_cast<double>(std::ranges::distance(marks.begin(), marked))})
                                           : display::equal(std::remainder(value, graduation.step), 0.0)
                                               ? std::optional{std::round((value - display::evaluate(list, evaluation, owner, rows.rails[ruler.rail].from)) / graduation.step)}
                                               : std::nullopt;
        if (tick) {
            return display::tick_label_of(list, graduation, value, *tick, document);
        }
    }
    return std::nullopt;
}

auto attract(const display::List& list,
             display::Evaluation& evaluation,
             display::List& base,
             std::uint32_t part,
             std::uint32_t component,
             std::span<double> trial,
             const ON_Interval& limit,
             const ON_Xform& gauge,
             const ON_2dPoint& pointer,
             const ON_3dPoint& anchor,
             std::optional<const CRhinoDoc&> document) -> std::optional<Magnet> {
    const display::Rows& rows = list.rows;
    const auto pickbox_radius = static_cast<double>(display::style_of(list, evaluation, rows.parts[part].style).pickbox_radius);
    const auto seen = [&](double value) {
        trial[component] = value;
        return ON_2dPoint{gauge * (placement_of(base, base.evaluations.front(), part, trial) * anchor)};
    };
    const ON_2dPoint asked = seen(trial[component]);
    const auto nearer = [&](const std::optional<Pull>& best, double value, std::optional<std::uint32_t> ruler) {
        const std::optional<double> distance = limit.Includes(value) ? std::optional{seen(value).DistanceTo(asked)} : std::nullopt;
        return distance && *distance <= pickbox_radius && (!best || *distance < best->distance) ? std::optional{Pull{.value = value, .distance = *distance, .ruler = ruler}} : best;
    };
    const std::optional<Pull> snapped =
        std::ranges::fold_left(drag_slice(rows, part, rows.scalars, &RasmRhinoDrag::snaps), std::optional<Pull>{}, [&](const std::optional<Pull>& best, const RasmRhinoScalar& snap) {
            return nearer(best, display::evaluate(list, evaluation, part, snap), std::nullopt);
        });
    const std::optional<Pull> rested = std::ranges::fold_left(rest_of(list, component), snapped, [&](const std::optional<Pull>& best, double rest) { return nearer(best, rest, std::nullopt); });
    return std::ranges::fold_left(
               rulers_of(rows, part, component) | std::views::filter([&](std::uint32_t primitive) {
                   const ON_Xform placed = gauge * evaluation.placements[rows.owners[primitive]].sized;
                   return has_flag(rows.primitives[primitive].data.ruler.flags, RasmRhinoRulerFlagBitsSnaps) && std::ranges::any_of(evaluation.marks[primitive].lines, [&](const ON_Line& line) {
                              const ON_3dPoint from = placed * line.from;
                              const ON_3dPoint to = placed * line.to;
                              return ON_Line{ON_3dPoint{from.x, from.y, 0.0}, ON_3dPoint{to.x, to.y, 0.0}}.MinimumDistanceTo(ON_3dPoint{pointer.x, pointer.y, 0.0}) <= pickbox_radius;
                          });
               }),
               rested,
               [&](const std::optional<Pull>& best, std::uint32_t primitive) {
                   return std::ranges::fold_left(evaluation.marks[primitive].values, best, [&](const std::optional<Pull>& nearest, double value) { return nearer(nearest, value, primitive); });
               })
        .transform([&](const Pull& pull) {
            const std::optional<ON_wString> label = pull.ruler.and_then([&](std::uint32_t primitive) { return ruler_label(list, evaluation, primitive, pull.value, document); });
            return Magnet{.value = pull.value, .name = label ? *label : display::format(list, rows.formats[rows.components[component].format], pull.value, document)};
        });
}

// --- [SETTLING]

auto apply_joins(const display::List& list, display::Evaluation& evaluation, const Hold& held, std::uint32_t primary, std::span<const double> initials, std::vector<double> settled)
    -> std::vector<double> {
    const display::Rows& rows = list.rows;
    const std::vector<std::uint32_t> members = drag_slice(rows, held.part, rows.joins, &RasmRhinoDrag::joins) | std::views::filter([&](const RasmRhinoJoin& join) {
                                                   return display::equal(display::evaluate(list, evaluation, *held.part, join.when), 1.0) && !std::ranges::contains(held.order, join.component)
                                                          && !std::ranges::contains(held.carried, join.component) && !has_flag(rows.components[join.component].flags, RasmRhinoComponentFlagBitsLocked);
                                               })
                                               | std::views::transform(&RasmRhinoJoin::component) | std::ranges::to<std::vector>();
    if (members.empty()) {
        return settled;
    }
    const ON_Interval own = limit_of(list, evaluation, held, primary);
    const std::optional<ON_Interval> window =
        std::ranges::fold_left(members, std::optional{ON_Interval{own.Min() - initials[primary], own.Max() - initials[primary]}}, [&](std::optional<ON_Interval> shared, std::uint32_t component) {
            const auto range = std::bit_cast<ON_Interval>(rows.components[component].range);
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

auto settle(display::List& list,
            display::Evaluation& evaluation,
            Hold& held,
            std::uint32_t primary,
            std::span<const double> initials,
            std::span<const double> before,
            std::span<const double> requested,
            Settlement settled) -> void {
    const display::Rows& rows = list.rows;
    const std::vector<double> joint = apply_joins(list, evaluation, held, primary, initials, std::move(settled.values));
    for (const std::uint32_t component :
         held.increments.keys() | std::views::filter([&rows](std::uint32_t written) { return !has_flag(rows.components[written].flags, RasmRhinoComponentFlagBitsLocked); })) {
        display::track(list, component, joint[component], std::ranges::contains(held.order, component) || component == primary ? requested[component] : joint[component]);
    }
    const auto step = [&rows](std::uint32_t component, double value) {
        const RasmRhinoComponent& row = rows.components[component];
        return row.increment > 0.0 ? std::lround((value - row.origin) / row.increment) : std::lround(value);
    };
    const id<NSHapticFeedbackPerformer> performer = NSHapticFeedbackManager.defaultPerformer;
    if (settled.capture && (!held.capture || held.capture->name != settled.capture->name)) {
        [performer performFeedbackPattern:NSHapticFeedbackPatternAlignment performanceTime:NSHapticFeedbackPerformanceTimeDefault];
    }
    if ((settled.clamped && !held.clamped) || std::ranges::any_of(held.increments.keys(), [&](std::uint32_t component) {
            const RasmRhinoFormat& format = rows.formats[rows.components[component].format];
            return (format.kind == RasmRhinoFormatKindItem || (format.kind == RasmRhinoFormatKindNumber && format.digits == 0))
                   && step(component, before[component]) != step(component, joint[component]);
        })) {
        [performer performFeedbackPattern:NSHapticFeedbackPatternLevelChange performanceTime:NSHapticFeedbackPerformanceTimeDefault];
    }
    held.capture = std::move(settled.capture);
    held.clamped = settled.clamped;
    held.lowering.mark();
}

auto shift_of(const display::List& list, Hold& held) -> ON_Xform {
    return held.part
        .transform([&](std::uint32_t part) {
            display::List& base = *held.base;
            display::Evaluation& evaluation = base.evaluations.front();
            return ON_Xform{
                placement_of(base, evaluation, part, currents_of(list, base, held)) * placement_of(base, evaluation, part, values_of(base, &display::Value::current)).Inverse(),
            };
        })
        .value_or(ON_Xform::IdentityTransformation);
}

auto follow_pointer(display::List& list, display::Evaluation& evaluation, Hold& held, const CRhinoViewport& viewport, const Pointer& pointer) -> void {
    const display::Rows& rows = list.rows;
    const std::uint32_t part = *held.part;
    const RasmRhinoPart& row = rows.parts[part];
    display::List& base = *held.base;
    display::Evaluation& based = base.evaluations.front();
    const std::optional<const CRhinoDoc&> document = document_of(held.document).transform([](const CRhinoDoc& opened) { return std::optional<const CRhinoDoc&>{opened}; }).value_or(std::nullopt);
    const ON_3dPoint point = pointer.snap.transform([&](const CRhinoSnapEvent& event) { return closest(held.settings, event.m_snap___point, viewport); }).value_or(pointer.point);
    const ON_Xform& gauge = gauge_of(row, evaluation);
    const auto rolling = [&viewport, &evaluation](const ON_3dPoint& place) {
        const ON_3dPoint pixel = evaluation.screen * place;
        return viewport.MouseTrackballVector(static_cast<int>(std::lround(pixel.x * evaluation.dpi)), static_cast<int>(std::lround(pixel.y * evaluation.dpi)));
    };
    const std::optional<std::array<ON_3dVector, 2>> trackball = row.frame_kind == RasmRhinoFrameKindScreen ? std::nullopt : std::optional{std::array{rolling(held.sampled), rolling(point)}};
    held.geared = row.frame_kind == RasmRhinoFrameKindScreen || row.frame_kind == RasmRhinoFrameKindFacing ? held.geared + ((point - held.sampled) * gear_of(pointer.modifiers)) : point;
    held.sampled = point;
    const std::vector<double> initials = values_of(base, &display::Value::current);
    const std::vector<double> currents = currents_of(list, base, held);
    const std::uint32_t primary = row.step.count != 0U ? row.step.first : held.order.empty() ? held.increments.keys().front() : held.order.front();
    std::vector<double> requested =
        pointer.typed ? [&] {
            std::vector<double> typed = currents;
            typed[primary] = *pointer.typed;
            return typed;
        }()
                      : invert(base, based, held, Sample{.pointer = held.geared, .start = held.start, .base = held.settings.base, .ray = pointer.ray, .trackball = trackball}, initials, currents);
    const ON_2dPoint seen{gauge * point};
    const ON_3dPoint anchor = placement_of(base, based, part, initials).Inverse() * held.start;
    Settlement settled{
        .values = currents,
        .capture = pointer.snap.transform([&](const CRhinoSnapEvent& event) { return Capture{.at = point, .name = ON_wString{RhinoApp().OsnapName(event.m_snap_mode)}}; }),
        .clamped = false,
    };
    for (const std::uint32_t component : pointer.typed ? std::span<const std::uint32_t>{&primary, 1U} : std::span<const std::uint32_t>{held.order}) {
        const ON_Interval limit = limit_of(list, evaluation, held, component);
        const double asked = requested[component];
        const double inside = std::clamp(asked, limit.Min(), limit.Max());
        settled.clamped = settled.clamped || !limit.Includes(asked);
        settled.values[component] = inside;
        if (pointer.typed || pointer.snap) {
            continue;
        }
        const std::optional<Magnet> pulled = attract(list, evaluation, base, part, component, settled.values, limit, gauge, seen, anchor, document);
        settled.values[component] = pulled ? pulled->value : std::clamp(round_to(rows.components[component], held.increments.find(component)->second, inside), limit.Min(), limit.Max());
        if (pulled) {
            settled.capture = Capture{.at = placement_of(base, based, part, settled.values) * anchor, .name = pulled->name};
        }
    }
    const RasmRhinoRange pressure = drag_of(rows, held.part)->pressure;
    const std::optional<double> pressed = pressure.count == 0U ? std::nullopt : pointer.pressure.and_then([&](double force) {
        const RasmRhinoComponent& gripped = rows.components[pressure.first];
        return display::value_at(std::bit_cast<ON_Interval>(gripped.range), has_flag(gripped.flags, RasmRhinoComponentFlagBitsLogarithmic), std::clamp(force, 0.0, 1.0));
    });
    if (pressed) {
        settled.values[pressure.first] = *pressed;
        requested[pressure.first] = *pressed;
    }
    settle(list, evaluation, held, primary, initials, currents, requested, std::move(settled));
}

auto pointer_evaluation(display::List& list, const Hold& held, const CRhinoViewport& viewport, const Pointer& pointer) -> std::expected<std::reference_wrapper<display::Evaluation>, Refusal> {
    return require(drag_of(list.rows, held.part).has_value(), Refusal::Declined).and_then([&] { return evaluation_at(list, viewport, pointer.at); });
}

auto require_hold(const display::Rows& rows, const Hold& held, std::uint32_t component) -> std::expected<void, Refusal> {
    return require(held.increments.contains(component) && !has_flag(rows.components[component].flags, RasmRhinoComponentFlagBitsLocked), Refusal::Declined);
}

auto assign(display::List& list, display::Evaluation& evaluation, Hold& held, std::uint32_t component, double value) -> void {
    const ON_Interval limit = limit_of(list, evaluation, held, component);
    const std::vector<double> currents = values_of(list, &display::Value::current);
    std::vector<double> requested = currents;
    std::vector<double> settled = currents;
    requested[component] = value;
    settled[component] = std::clamp(value, limit.Min(), limit.Max());
    settle(list,
           evaluation,
           held,
           component,
           values_of(list, &display::Value::initial),
           currents,
           requested,
           Settlement{.values = std::move(settled), .capture = std::nullopt, .clamped = !limit.Includes(value)});
}

}

// --- [VALUES]

auto press(const std::shared_ptr<display::List>& list, std::uint32_t part, const CRhinoViewport& viewport, const Pointer& pointer, std::uint32_t document) -> std::expected<Hold, Refusal> {
    display::List& target = *list;
    const display::Rows& rows = target.rows;
    if (part >= rows.parts.size()) {
        return std::unexpected{Refusal::OutOfRange};
    }
    const RasmRhinoPart& row = rows.parts[part];
    std::vector<std::uint32_t> components;
    std::ranges::set_union(rows.facts[part].writes, display::indices_of(row.step), std::back_inserter(components));
    return require(!has_flag(row.flags, RasmRhinoPartFlagBitsDisabled) && !has_flag(rows.presence, RasmRhinoPresenceFlagBitsDisabled)
                       && std::ranges::any_of(components, [&rows](std::uint32_t component) { return !has_flag(rows.components[component].flags, RasmRhinoComponentFlagBitsLocked); }),
                   Refusal::Declined)
        .and_then([&] { return evaluation_at(target, viewport, pointer.at); })
        .and_then([&](display::Evaluation& evaluation) {
            const ON_Xform motions = outer_of(target, evaluation, part, values_of(target, &display::Value::current));
            return settings_of(target, evaluation, part, motions * display::framing_of(target, evaluation, part, display::Source::Current), motions, pointer.point, document)
                .transform([&](Settings settings) {
                    std::flat_map<std::uint32_t, double> increments =
                        components | std::views::transform([&](std::uint32_t component) { return std::pair{component, increment_of(target, evaluation, part, component, gauge_of(row, evaluation))}; })
                        | std::ranges::to<std::flat_map<std::uint32_t, double>>();
                    display::hold(target);
                    display::List base = display::base_of(target, evaluation);
                    display::enter(target,
                                   display::Interaction{
                                       .hovered = target.interaction.hovered,
                                       .pressed = display::Press{.part = part, .faulted = false},
                                       .focused = target.interaction.focused,
                                       .modifiers = pointer.modifiers,
                                   },
                                   pointer.at);
                    return Hold{
                        .settings = std::move(settings),
                        .base = std::move(base),
                        .lowering = Lowering{list},
                        .increments = std::move(increments),
                        .order = drag_slice(rows, part, rows.motions, &RasmRhinoDrag::motions)
                                 | std::views::transform([](const RasmRhinoMotion& motion) { return display::indices_of(motion.components); }) | std::views::join | std::ranges::to<std::vector>(),
                        .start = pointer.point,
                        .sampled = pointer.point,
                        .geared = pointer.point,
                        .part = part,
                        .document = document,
                    };
                });
        });
}

auto press(const std::shared_ptr<display::List>& list, std::span<const std::uint32_t> components, std::uint32_t document) -> std::expected<Hold, Refusal> {
    const display::Rows& rows = list->rows;
    return require(std::ranges::all_of(components, [&rows](std::uint32_t component) { return component < rows.components.size(); }), Refusal::OutOfRange)
        .and_then([&] {
            return require(std::ranges::any_of(components, [&rows](std::uint32_t component) { return !has_flag(rows.components[component].flags, RasmRhinoComponentFlagBitsLocked); }),
                           Refusal::Declined);
        })
        .transform([&] {
            std::flat_map<std::uint32_t, double> increments = components
                                                              | std::views::transform([&rows](std::uint32_t component) { return std::pair{component, rows.components[component].increment}; })
                                                              | std::ranges::to<std::flat_map<std::uint32_t, double>>();
            display::hold(*list);
            return Hold{
                .lowering = Lowering{list},
                .increments = std::move(increments),
                .document = document,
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
        return shift_of(list, held);
    });
}

auto move(display::List& list, Hold& held, std::uint32_t component, double value, display::Clock::time_point now) -> void {
    if (require_hold(list.rows, held, component)) {
        assign(list, display::viewless(list, now), held, component, value);
    }
}

auto apply_move(display::List& list, Hold& held, std::uint32_t component, double value, display::Clock::time_point now) -> std::expected<ON_Xform, Refusal> {
    return require_hold(list.rows, held, component).transform([&] {
        assign(list, display::viewless(list, now), held, component, value);
        return shift_of(list, held);
    });
}

auto step_value(const display::List& list, std::uint32_t component, double value, double steps) -> double {
    const RasmRhinoComponent& row = list.rows.components[component];
    const auto range = std::bit_cast<ON_Interval>(row.range);
    return std::clamp(round_to(row,
                               row.increment,
                               has_flag(row.flags, RasmRhinoComponentFlagBitsLogarithmic) ? value * std::pow((row.range.t0 + row.increment) / row.range.t0, steps) : value + (steps * row.increment)),
                      range.Min(),
                      range.Max());
}

auto increments_across(const display::List& list, std::uint32_t component) -> double {
    const RasmRhinoComponent& row = list.rows.components[component];
    const auto soft = std::bit_cast<ON_Interval>(row.soft);
    const ON_Interval shown = soft.IsInterval() ? soft : std::bit_cast<ON_Interval>(row.range);
    const double across = has_flag(row.flags, RasmRhinoComponentFlagBitsLogarithmic) ? std::log(shown.Max() / shown.Min()) / std::log((row.range.t0 + row.increment) / row.range.t0)
                                                                                     : (shown.Max() - shown.Min()) / row.increment;
    return std::isfinite(across) && across > 0.0 ? across : 0.0;
}

auto rest_of(const display::List& list, std::uint32_t component) -> std::optional<double> {
    const std::span<const RasmRhinoScalar> rest = display::slice(list.rows.scalars, list.rows.components[component].rest);
    return rest.empty() ? std::nullopt : std::optional{rest.front().constant};
}

auto gear_of(std::uint32_t modifiers) -> double {
    const CRhinoAppModelAidSettings& aids = RhinoApp().AppSettings().ModelAidSettings();
    const auto ratio = [&aids, modifiers](NSEventModifierFlags flag, double step) {
        return (static_cast<NSEventModifierFlags>(modifiers) & flag) != 0U && std::isnormal(aids.m_nudge_key_step) && std::isnormal(step) ? step / aids.m_nudge_key_step : 1.0;
    };
    return ratio(NSEventModifierFlagShift, aids.m_shift_nudge_key_step) * ratio(NSEventModifierFlagCommand, aids.m_ctrl_nudge_key_step);
}

// --- [GETTERS]

auto apply(const Settings& settings, CRhinoGetPoint& getter) -> void {
    const auto flag = [mask = settings.flags](RasmRhinoDragFlagBits bit) { return has_flag(mask, bit); };
    const auto permits = [&flag](RasmRhinoDragFlagBits bit) -> BOOL32 { return flag(bit) ? TRUE : FALSE; };
    auto* const xform = dynamic_cast<CRhinoGetXform*>(&getter);
    static_cast<void>(settings.constraint.visit(Overloaded{
        [](std::monostate) { return true; },
        [&getter]<typename Shape>(const Shape& shape) { return getter.Constrain(shape) != 0; },
        [&getter, &settings](const ON_Plane& plane) { return getter.Constrain(plane, settings.elevator != 0) != 0; },
        [&getter, off = flag(RasmRhinoDragFlagBitsOffObject)](const Geometric& geometric) {
            return geometric.geometry.visit(Overloaded{
                [&getter, off](const std::shared_ptr<const ON_Curve>& curve) { return getter.Constrain(*curve, off) != 0; },
                [&getter, off](const std::shared_ptr<const ON_Surface>& surface) { return getter.Constrain(*surface, off) != 0; },
                [&getter, &geometric, off](const std::shared_ptr<const ON_Brep>& brep) { return getter.Constrain(*brep, geometric.wire_density, geometric.face, off) != 0; },
                [&getter, &geometric, off](const std::shared_ptr<const ON_Mesh>& mesh) { return getter.ConstrainEx(*mesh, off, geometric.offset) != 0; },
                [&getter, &geometric, off](const std::shared_ptr<const ON_SubD>& subd) { return getter.ConstrainEx(*subd, off, geometric.offset) != 0; },
                [](const auto&) { return false; },
            });
        },
        [&getter, &flag](ConstructionPlane) { return getter.ConstrainToConstructionPlane(flag(RasmRhinoDragFlagBitsThroughBase), flag(RasmRhinoDragFlagBitsProjectsSnaps)) != 0; },
        [&getter](TargetPlane) { return getter.ConstrainToTargetPlane() != 0; },
        [&getter](const VirtualPlane& virtual_plane) { return getter.ConstrainToVirtualCPlaneIntersection(virtual_plane.plane) != 0; },
    }));
    if (settings.base && xform != nullptr) {
        xform->SetBasePoint(*settings.base, true);
    } else if (settings.base) {
        getter.SetBasePoint(*settings.base, true);
    }
    if (settings.base_object) {
        getter.SetBaseObjRef(*settings.base_object);
    }
    if (settings.distance) {
        getter.ConstrainDistanceFromBasePoint(*settings.distance);
    }
    static_cast<void>(getter.AddSnapPoints(static_cast<int>(settings.snap_points.size()), settings.snap_points.data()));
    for (const ON_3dPoint& point : settings.construction_points) {
        static_cast<void>(getter.AddConstructionPoint(point));
    }
    getter.PermitObjectSnap(permits(RasmRhinoDragFlagBitsObjectSnap));
    getter.PermitOrthoSnap(permits(RasmRhinoDragFlagBitsOrtho));
    if (settings.base && flag(RasmRhinoDragFlagBitsTrackingLine)) {
        getter.DrawLineFromPoint(*settings.base, TRUE);
    }
    getter.PermitFromOption(permits(RasmRhinoDragFlagBitsFrom));
    getter.PermitTabMode(flag(RasmRhinoDragFlagBitsTab));
    getter.EnableCurveSnapTangentBar(permits(RasmRhinoDragFlagBitsCurveMarks));
    getter.EnableCurveSnapPerpBar(permits(RasmRhinoDragFlagBitsCurveMarks));
    getter.EnableCurveSnapArrow(permits(RasmRhinoDragFlagBitsCurveMarks));
    getter.PermitElevatorMode(settings.elevator);
    if (xform != nullptr) {
        for (const CRhinoObjRef& preview : settings.previews) {
            if (const CRhinoObject* const object = preview.Object()) {
                xform->AppendObject(object);
            }
        }
    }
}

auto apply(const Settings& settings, CRhinoGripUserInterfaceObject& grip) -> void {
    grip.ClearConstraints();
    grip.ClearSnapPoints();
    static_cast<void>(settings.constraint.visit(Overloaded{
        [&grip](const ON_Line& line) { return grip.Constrain(line); },
        [&grip](const ON_Arc& arc) { return grip.Constrain(arc); },
        [&grip](const ON_Circle& circle) { return grip.Constrain(circle); },
        [&grip](const Geometric& geometric) { return display::cast<ON_Curve>(geometric.geometry).transform([&grip](const ON_Curve& curve) { return grip.Constrain(curve); }).value_or(false); },
        [](const auto&) { return false; },
    }));
    grip.PermitObjectSnap(has_flag(settings.flags, RasmRhinoDragFlagBitsObjectSnap));
    static_cast<void>(grip.AddSnapPoints(static_cast<int>(settings.snap_points.size()), settings.snap_points.data()));
}

}
