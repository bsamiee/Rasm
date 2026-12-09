#import <AppKit/NSEvent.h>
#import <AppKit/NSHapticFeedback.h>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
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

static_assert(gumball_modes[rasm_rhino_motion_kind_rotate][4] == gb_mode_rotatez && gumball_modes[rasm_rhino_motion_kind_scale][3] == gb_mode_scalexy);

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
    std::vector<double> initials;
    std::vector<double> currents;
    std::vector<double> requested;
    std::vector<double> settled;
    std::optional<Capture> capture{};
    std::uint32_t primary;
    bool clamped{};
};

struct Solve_context {
    display::Reader reader;
    std::reference_wrapper<const rasm_rhino_motion> motion;
    std::span<const double> initial;
    std::span<const double> current;
    std::span<double> next;
    ON_3dPoint pointer;
    ON_3dPoint start;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ROWS]

auto drag_of(const display::Rows& rows [[clang::lifetimebound]], std::optional<std::uint32_t> part) -> std::optional<const rasm_rhino_drag&> {
    return part.and_then([&rows](std::uint32_t index) {
        const rasm_rhino_input& input = rows.parts[index].input;
        return input.kind == rasm_rhino_input_kind_hold ? std::optional<const rasm_rhino_drag&>{rows.drags[input.drag]} : std::nullopt;
    });
}

template <typename Element>
auto drag_slice(const display::Rows& rows, std::optional<std::uint32_t> part, const std::vector<Element>& pool [[clang::lifetimebound]], rasm_rhino_range rasm_rhino_drag::* range)
    -> std::span<const Element> {
    return drag_of(rows, part).transform([&pool, range](const rasm_rhino_drag& drag) { return display::slice(pool, drag.*range); }).value_or(std::span<const Element>{});
}

auto values_of(const display::List& list, double display::Value::* field) -> std::vector<double> { return list.values | std::views::transform(field) | std::ranges::to<std::vector>(); }

auto currents_of(const display::List& list, const Hold& held, const Drag& drag) -> std::vector<double> {
    std::vector<double> currents = values_of(drag.base, &display::Value::current);
    for (const std::uint32_t component : std::array{std::span{held.increments.keys()}, std::span{drag.carried}} | std::views::join) {
        currents[component] = list.values[component].current;
    }
    return currents;
}

auto points_of(const display::Reader& reader, rasm_rhino_range places, const ON_Xform& outer) -> std::vector<ON_3dPoint> {
    const ON_3dPointArray placed = places_of(reader, places);
    return placed | std::views::transform([&outer](const ON_3dPoint& point) { return outer * point; }) | std::ranges::to<std::vector>();
}

auto rulers_of(const display::Rows& rows [[clang::lifetimebound]], std::optional<std::uint32_t> part, std::uint32_t component) {
    return drag_slice(rows, part, rows.motions, &rasm_rhino_drag::motions)
           | std::views::filter([component](const rasm_rhino_motion& motion) { return motion.kind == rasm_rhino_motion_kind_along && display::contains(motion.components, component); })
           | std::views::transform([&rows](const rasm_rhino_motion& motion) {
                 return display::indices_of(rows.primitives) | std::views::filter([&rows, rail = motion.rail](std::uint32_t primitive) {
                            return rows.primitives[primitive].kind == rasm_rhino_primitive_kind_ruler && rows.primitives[primitive].data.ruler.rail == rail;
                        });
             })
           | std::views::join;
}

// --- [MAPS]

auto frame_of(const display::Reader& reader, const rasm_rhino_motion& motion) -> std::optional<Frame> {
    if (display::moves_plane(motion)) {
        return std::nullopt;
    }
    const ON_Plane plane = frame_at(reader, motion.plane, motion.origin);
    std::optional<Frame> frame{Frame{.plane = plane, .directions = {plane.xaxis, plane.yaxis, plane.zaxis}, .slots = {}, .count = static_cast<std::size_t>(std::popcount(motion.axes))}};
    std::ranges::copy(std::views::indices(coordinates) | std::views::filter([mask = motion.axes](std::size_t axis) { return (mask & (1U << axis)) != 0U; }), frame->slots.begin());
    return frame;
}

template <std::ranges::input_range Motions>
auto product_of(const display::Reader& reader, Motions&& motions, std::span<const double> values) -> ON_Xform {
    return std::ranges::fold_left(std::forward<Motions>(motions), ON_Xform::IdentityTransformation, [&](const ON_Xform& product, const rasm_rhino_motion& motion) {
        return ON_Xform{product * motion_of(reader, motion, display::slice(values, motion.components))};
    });
}

auto placement_of(const display::Reader& reader, std::span<const double> values) -> ON_Xform { return product_of(reader, display::slice(reader.rows().motions, reader.row().motions), values); }

auto outer_of(const display::Reader& reader, std::span<const double> values) -> ON_Xform {
    const display::Rows& rows = reader.rows();
    return product_of(
        reader,
        display::slice(rows.motions, reader.row().motions) | std::views::filter([&](const rasm_rhino_motion& motion) {
            return std::ranges::none_of(drag_slice(rows, reader.part(), rows.motions, &rasm_rhino_drag::motions), [&](const rasm_rhino_motion& held) { return display::same(rows, motion, held); })
                   && std::ranges::none_of(display::indices_of(motion.components), [&](std::uint32_t component) { return std::ranges::binary_search(rows.facts[reader.part()].writes, component); });
        }),
        values);
}

// --- [CONSTRAINTS]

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

auto rail_of(const display::Reader& reader, const rasm_rhino_rail& rail) -> std::shared_ptr<const ON_Curve> {
    return rail.places.count != 0U ? std::shared_ptr<const ON_Curve>{curve_of(reader, rail.places, rail.degree, rasm_rhino_path_flags{})}
                                   : reader.rows().geometries[rail.geometry].visit(Overloaded{
                                         [](const std::shared_ptr<const ON_Curve>& curve) { return curve; },
                                         [](const auto&) -> std::shared_ptr<const ON_Curve> { __builtin_verbose_trap("rasm-rhino", "rail geometry decoded as a curve holds another class"); },
                                     });
}

auto freedom_of(const display::Reader& reader, const rasm_rhino_motion& motion, const ON_3dPoint& handle) -> Freedom {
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

auto motion_constraint_of(const display::Reader& reader, const rasm_rhino_motion& motion, const ON_3dPoint& handle) -> Constraint {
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
        return rail ? Constraint{Geometric{.geometry = std::move(rail), .offset = 0.0, .wire_density = -1, .face = -1}} : Constraint{std::monostate{}};
    }
    }
    unreachable_enumerator();
}

auto shape_of(const display::Reader& reader, std::span<const rasm_rhino_motion> motions, const ON_3dPoint& handle) -> Constraint {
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

auto drag_constraint_of(const display::Reader& reader, const rasm_rhino_drag& drag, const ON_Xform& outer, const ON_Xform& motions, const ON_3dPoint& start) -> std::expected<Constraint, Refusal> {
    const rasm_rhino_constraint& stated = drag.constraint;
    const rasm_rhino_constraint_data& data = stated.data;
    const auto as = []<typename Shape>(Shape shape) { return Constraint{std::move(shape)}; };
    const auto to_outer = [&outer](Constraint shape) { return transform_constraint(std::move(shape), outer); };
    switch (stated.kind) {
    case rasm_rhino_constraint_kind_none:
        return transform_constraint(shape_of(reader, display::slice(reader.rows().motions, drag.motions), motions.Inverse() * start), motions);
    case rasm_rhino_constraint_kind_line:
        return line_of(data.line).transform(as).and_then(to_outer);
    case rasm_rhino_constraint_kind_arc:
        return arc_of(data.arc).transform(as).and_then(to_outer);
    case rasm_rhino_constraint_kind_circle:
        return circle_of(data.circle).transform(as).and_then(to_outer);
    case rasm_rhino_constraint_kind_plane:
        return plane_of(data.plane).transform(as).and_then(to_outer);
    case rasm_rhino_constraint_kind_sphere:
        return sphere_of(data.sphere).transform(as).and_then(to_outer);
    case rasm_rhino_constraint_kind_cylinder:
        return cylinder_of(data.cylinder).transform(as).and_then(to_outer);
    case rasm_rhino_constraint_kind_geometry:
        return to_outer(Geometric{.geometry = reader.rows().geometries[data.geometry], .offset = stated.offset, .wire_density = stated.wire_density, .face = stated.face});
    case rasm_rhino_constraint_kind_construction_plane:
        return Construction_plane{};
    case rasm_rhino_constraint_kind_target_plane:
        return Target_plane{};
    case rasm_rhino_constraint_kind_virtual_plane:
        return plane_of(data.plane).transform([](const ON_Plane& plane) { return Constraint{Virtual_plane{.plane = plane}}; }).and_then(to_outer);
    }
    unreachable_enumerator();
}

auto settings_of(const display::Reader& reader, const ON_Xform& outer, const ON_Xform& motions, const ON_3dPoint& start, std::uint32_t document) -> std::expected<Settings, Refusal> {
    const display::Rows& rows = reader.rows();
    return drag_of(rows, reader.part())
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
                        .previews = display::slice(rows.objects, drag.previews)
                                    | std::views::transform([document](const ON_UUID& id) {
                                          const CRhinoObject* const object = CRhinoObject::FromId(document, id);
                                          return object == nullptr ? std::optional<CRhinoObjRef>{} : std::optional{CRhinoObjRef{object}};
                                      })
                                    | std::views::join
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

// --- [VIEWS]

auto evaluation_at(display::List& list, const CRhinoViewport& viewport, display::Clock::time_point now) -> std::expected<std::reference_wrapper<display::Evaluation>, Refusal> {
    return require(std::ranges::contains(list.evaluations, viewport.RuntimeSerialNumber(), &display::Evaluation::viewport), Refusal::declined)
        .and_then([&viewport] { return present(viewport.DisplayPipeline(), Refusal::declined); })
        .transform([&list, now](CRhinoDisplayPipeline& pipeline) { return std::ref(display::evaluation_of(list, pipeline, now)); });
}

auto gauge_of(const display::Reader& reader) -> const ON_Xform& { return reader.row().frame_kind == rasm_rhino_frame_kind_screen ? ON_Xform::IdentityTransformation : reader.evaluation().screen; }

// --- [INCREMENTS]

auto increment_of(const display::Reader& reader, std::uint32_t component) -> double {
    const display::Rows& rows = reader.rows();
    const rasm_rhino_component& row = rows.components[component];
    if (!magic_enum::enum_flags_test(row.flags, rasm_rhino_component_flags_adaptive)) {
        return row.increment;
    }
    const double value = reader.list().values[component].current;
    for (const std::uint32_t primitive : rulers_of(rows, reader.part(), component)) {
        const display::Reader owner = reader.at(rows.owners[primitive]);
        const rasm_rhino_ruler& ruler = rows.primitives[primitive].data.ruler;
        const ON_Xform placed = gauge_of(reader) * owner.placement().sized;
        for (const rasm_rhino_graduation& graduation :
             display::slice(rows.graduations, ruler.graduations) | std::views::filter([](const rasm_rhino_graduation& held) { return held.marks.count == 0U; })) {
            const double tick = graduation.step / std::max(graduation.divisions, 1U);
            std::array<ON_3dPoint, 2> points{};
            std::array<ON_3dVector, 2> tangents{};
            sample(owner, rows.rails[ruler.rail], std::array{value, value + tick}, points, tangents);
            if (points[0].IsValid() && points[1].IsValid() && ON_2dPoint{placed * points[0]}.DistanceTo(ON_2dPoint{placed * points[1]}) >= 1.0) {
                return tick;
            }
        }
    }
    return row.increment;
}

// --- [INVERSES]

auto position_of(const Solve_context& solving, std::size_t index, double value) -> double { return motion_value_of(solving.reader, solving.motion, index, value); }

auto value_of(const Solve_context& solving, std::size_t index, double placed) -> double {
    const display::Rows& rows = solving.reader.rows();
    const rasm_rhino_motion& motion = solving.motion;
    const std::span<const rasm_rhino_scalar> spans = display::slice(rows.scalars, motion.spans);
    if (spans.empty()) {
        return placed;
    }
    const rasm_rhino_component& component = rows.components[motion.components.first + index];
    const ON_Interval reach{evaluate(solving.reader, spans[2U * index]), evaluate(solving.reader, spans[(2U * index) + 1U])};
    return std::isnormal(reach.Length()) ? display::value_at(std::bit_cast<ON_Interval>(component.range),
                                                             magic_enum::enum_flags_test(component.flags, rasm_rhino_component_flags_logarithmic),
                                                             reach.NormalizedParameterAt(placed))
                                               .value_or(solving.current[index])
                                         : solving.current[index];
}

template <std::invocable<std::size_t, std::size_t> Solve>
auto solve_axes(const Solve_context& solving, const Frame& frame, Solve solve) -> void {
    std::ranges::transform(std::views::indices(frame.count), frame.axes(), solving.next.begin(), solve);
}

auto along_of(const Solve_context& solving) -> std::optional<double> {
    const rasm_rhino_rail& rail = solving.reader.rows().rails[solving.motion.get().rail];
    const std::shared_ptr<const ON_Curve> curve = rail_of(solving.reader, rail);
    double parameter = 0.0;
    if (!curve || !curve->GetClosestPoint(solving.pointer, &parameter)) {
        return std::nullopt;
    }
    const ON_Interval domain = curve->Domain();
    const ON_Interval head{domain.Min(), parameter};
    double whole = 0.0;
    double reached = 0.0;
    const ON_Interval scale{evaluate(solving.reader, rail.from), evaluate(solving.reader, rail.to)};
    const bool logarithmic = magic_enum::enum_flags_test(rail.flags, rasm_rhino_rail_flags_logarithmic);
    return (!magic_enum::enum_flags_test(rail.flags, rasm_rhino_rail_flags_by_length) ? std::optional{domain.NormalizedParameterAt(parameter)}
            : !curve->GetLength(&whole) || !std::isnormal(whole)                      ? std::nullopt
            : head.Length() <= 0.0                                                    ? std::optional{0.0}
            : curve->GetLength(&reached, 1.0e-8, &head)                               ? std::optional{reached / whole}
                                                                                      : std::nullopt)
        .and_then(
            [&](double along) { return display::value_at(scale, logarithmic, curve->IsClosed() ? along + std::round(display::fraction_of(scale, logarithmic, solving.current[0]) - along) : along); });
}

auto solve_rotation(const Solve_context& solving, const Frame& frame, const std::optional<std::array<ON_3dVector, 2>>& trackball, const ON_Xform& carried) -> void {
    const rasm_rhino_motion& motion = solving.motion;
    const ON_3dPoint& origin = frame.plane.origin;
    if (frame.count == 1U) {
        const ON_3dVector& axis = frame.directions[frame.slots[0]];
        const auto projected = [&axis, &origin](const ON_3dPoint& point) {
            const ON_3dVector offset = point - origin;
            return offset - ((offset * axis) * axis);
        };
        const ON_3dVector from = projected(motion_of(solving.reader, motion, solving.current) * motion_of(solving.reader, motion, solving.initial).Inverse() * solving.start);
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
    if ((basis.Inverse() * rolled * motion_of(solving.reader, motion, solving.current) * basis).Inverse().DecomposeRigid(translation, rotation) != 0 && rotation.GetYawPitchRoll(yaw, pitch, roll)) {
        solve_axes(solving, frame, [&](std::size_t index, std::size_t axis) {
            const double reference = position_of(solving, index, solving.current[index]);
            return value_of(solving, index, reference - std::remainder(reference - std::array{-roll, -pitch, -yaw}[axis], 2.0 * std::numbers::pi));
        });
    }
}

auto solve_motion(const Solve_context& solving, const Sample& sample, const Carry& carry) -> void {
    const rasm_rhino_motion& motion = solving.motion;
    const std::optional<Frame> frame = frame_of(solving.reader, motion);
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
    case rasm_rhino_motion_kind_translate: {
        const std::optional<ON_3dPoint> base = sample.base.transform([&carry](const ON_3dPoint& point) { return carry.start * point; });
        solve_axes(solving, *frame, [&](std::size_t index, std::size_t axis) {
            const ON_3dVector& direction = frame->directions[axis];
            return value_of(solving, index, base ? (solving.pointer - *base) * direction : position_of(solving, index, solving.initial[index]) + ((solving.pointer - solving.start) * direction));
        });
        return;
    }
    case rasm_rhino_motion_kind_rotate:
        solve_rotation(solving, *frame, sample.trackball, carry.pointer);
        return;
    case rasm_rhino_motion_kind_scale: {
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
    case rasm_rhino_motion_kind_along:
        solving.next[0] = along_of(solving).value_or(solving.current[0]);
        return;
    }
    unreachable_enumerator();
}

auto invert(const display::Reader& reader, const Sample& sample, std::span<const double> initials, std::span<const double> currents) -> std::vector<double> {
    const display::Rows& rows = reader.rows();
    std::vector<double> requested = currents | std::ranges::to<std::vector>();
    const ON_Xform into = outer_of(reader, currents).Inverse();
    Carry carry{.pointer = into, .start = into};
    for (const rasm_rhino_motion& motion : drag_slice(rows, reader.part(), rows.motions, &rasm_rhino_drag::motions)) {
        const Solve_context solving{
            .reader = reader,
            .motion = motion,
            .initial = display::slice(initials, motion.components),
            .current = display::slice(currents, motion.components),
            .next = display::slice(requested, motion.components),
            .pointer = carry.pointer * sample.pointer,
            .start = carry.start * sample.start,
        };
        solve_motion(solving, sample, carry);
        carry = Carry{
            .pointer = motion_of(reader, motion, solving.next).Inverse() * carry.pointer,
            .start = motion_of(reader, motion, solving.initial).Inverse() * carry.start,
        };
    }
    return requested;
}

// --- [LIMITS]

auto limit_of(const display::List& list, display::Evaluation& evaluation, const Hold& held, std::uint32_t component) -> ON_Interval {
    const display::Rows& rows = list.rows;
    return held.drag
        .and_then([&](const Drag& drag) {
            const display::Reader reader{list, evaluation, drag.part};
            const std::span<const rasm_rhino_scalar> limits = drag_slice(rows, drag.part, rows.scalars, &rasm_rhino_drag::limits);
            const auto found = std::ranges::find(drag.order, component);
            const auto pair = 2U * static_cast<std::size_t>(std::ranges::distance(drag.order.begin(), found));
            return found != drag.order.end() && pair < limits.size() ? std::optional{ON_Interval{evaluate(reader, limits[pair]), evaluate(reader, limits[pair + 1U])}} : std::nullopt;
        })
        .value_or(std::bit_cast<ON_Interval>(rows.components[component].range));
}

auto round_to(const rasm_rhino_component& component, double increment, double value) -> double {
    const double ratio = (component.range.t0 + increment) / component.range.t0;
    return !(increment > 0.0) || !std::isfinite(increment) ? value
           : magic_enum::enum_flags_test(component.flags, rasm_rhino_component_flags_logarithmic)
               ? (std::isnormal(std::log(ratio)) && component.origin > 0.0 && value > 0.0 ? component.origin * std::pow(ratio, std::round(std::log(value / component.origin) / std::log(ratio)))
                                                                                          : value)
               : component.origin + (std::round((value - component.origin) / increment) * increment);
}

// --- [MAGNETS]

auto ruler_label(const display::Reader& reader, std::uint32_t primitive, double value, std::optional<const CRhinoDoc&> document) -> std::optional<ON_wString> {
    const display::Rows& rows = reader.rows();
    const rasm_rhino_ruler& ruler = rows.primitives[primitive].data.ruler;
    for (const rasm_rhino_graduation& graduation : display::slice(rows.graduations, ruler.graduations) | std::views::reverse) {
        const std::span<const rasm_rhino_scalar> marks = display::slice(rows.scalars, graduation.marks);
        const auto marked = std::ranges::find_if(marks, [&](const rasm_rhino_scalar& mark) { return display::equal(evaluate(reader, mark), value); });
        const std::optional<double> tick = !marks.empty() ? (marked == marks.end() ? std::nullopt : std::optional{static_cast<double>(std::ranges::distance(marks.begin(), marked))})
                                           : display::equal(std::remainder(value, graduation.step), 0.0)
                                               ? std::optional{std::round((value - evaluate(reader, rows.rails[ruler.rail].from)) / graduation.step)}
                                               : std::nullopt;
        if (tick) {
            return display::tick_label_of(reader.list(), graduation, value, *tick, document);
        }
    }
    return std::nullopt;
}

auto attract(const display::Reader& reader,
             const display::Reader& base,
             std::uint32_t component,
             std::span<double> trial,
             const ON_Interval& limit,
             const ON_3dPoint& pointer,
             const ON_3dPoint& anchor,
             std::optional<const CRhinoDoc&> document) -> std::optional<Magnet> {
    const display::Rows& rows = reader.rows();
    const ON_Xform& gauge = gauge_of(reader);
    const ON_3dPoint at{ON_2dPoint{gauge * pointer}};
    const double pickbox_radius = style_of(reader, reader.row().style).pickbox_radius;
    const auto seen = [&](double value) {
        trial[component] = value;
        return ON_2dPoint{gauge * (placement_of(base, trial) * anchor)};
    };
    const ON_2dPoint asked = seen(trial[component]);
    const auto nearer = [&](const std::optional<Pull>& best, double value, std::optional<std::uint32_t> ruler) {
        const std::optional<double> distance = limit.Includes(value) ? std::optional{seen(value).DistanceTo(asked)} : std::nullopt;
        return distance && *distance <= pickbox_radius && (!best || *distance < best->distance) ? std::optional{Pull{.value = value, .distance = *distance, .ruler = ruler}} : best;
    };
    const std::optional<Pull> snapped = std::ranges::fold_left(drag_slice(rows, reader.part(), rows.scalars, &rasm_rhino_drag::snaps),
                                                               std::optional<Pull>{},
                                                               [&](const std::optional<Pull>& best, const rasm_rhino_scalar& snap) { return nearer(best, evaluate(reader, snap), std::nullopt); });
    const std::optional<Pull> rested =
        std::ranges::fold_left(rest_of(reader.list(), component), snapped, [&](const std::optional<Pull>& best, double rest) { return nearer(best, rest, std::nullopt); });
    return std::ranges::fold_left(
               rulers_of(rows, reader.part(), component) | std::views::filter([&](std::uint32_t primitive) {
                   const ON_Xform placed = gauge * reader.at(rows.owners[primitive]).placement().sized;
                   return magic_enum::enum_flags_test(rows.primitives[primitive].data.ruler.flags, rasm_rhino_ruler_flags_snaps)
                          && std::ranges::any_of(reader.cache(primitive).marks.lines,
                                                 [&](const ON_Line& line) { return ON_Line{ON_2dPoint{placed * line.from}, ON_2dPoint{placed * line.to}}.MinimumDistanceTo(at) <= pickbox_radius; });
               }),
               rested,
               [&](const std::optional<Pull>& best, std::uint32_t primitive) {
                   return std::ranges::fold_left(reader.cache(primitive).marks.values, best, [&](const std::optional<Pull>& nearest, double value) { return nearer(nearest, value, primitive); });
               })
        .transform([&](const Pull& pull) {
            const std::optional<ON_wString> label = pull.ruler.and_then([&](std::uint32_t primitive) { return ruler_label(reader.at(rows.owners[primitive]), primitive, pull.value, document); });
            return Magnet{.value = pull.value, .name = label ? *label : display::format(reader.list(), rows.formats[rows.components[component].format], pull.value, document)};
        });
}

// --- [SETTLING]

auto joined(const display::List& list, display::Evaluation& evaluation, const Hold& held, Settlement settlement) -> Settlement {
    if (!held.drag) {
        return settlement;
    }
    const Drag& drag = *held.drag;
    const display::Rows& rows = list.rows;
    const display::Reader reader{list, evaluation, drag.part};
    const std::vector<std::uint32_t> members = drag_slice(rows, drag.part, rows.joins, &rasm_rhino_drag::joins)
                                               | std::views::filter([&](const rasm_rhino_join& join) {
                                                     return !display::is_locked(rows, join.component) && !std::ranges::contains(drag.order, join.component)
                                                            && !std::ranges::contains(drag.carried, join.component) && display::equal(evaluate(reader, join.when), 1.0);
                                                 })
                                               | std::views::transform(&rasm_rhino_join::component)
                                               | std::ranges::to<std::vector>();
    if (members.empty()) {
        return settlement;
    }
    const std::vector<double>& initials = settlement.initials;
    const ON_Interval own = limit_of(list, evaluation, held, settlement.primary);
    const double origin = initials[settlement.primary];
    const std::optional<ON_Interval> window =
        std::ranges::fold_left(members, std::optional{ON_Interval{own.Min() - origin, own.Max() - origin}}, [&](std::optional<ON_Interval> shared, std::uint32_t component) {
            const auto range = std::bit_cast<ON_Interval>(rows.components[component].range);
            return shared.and_then(
                [&](ON_Interval open) { return open.Intersection(ON_Interval{range.Min() - initials[component], range.Max() - initials[component]}) ? std::optional{open} : std::nullopt; });
        });
    const double asked = settlement.settled[settlement.primary] - origin;
    const double delta = window ? std::clamp(asked, window->Min(), window->Max()) : 0.0;
    if (!window || !window->Includes(asked)) {
        settlement.settled[settlement.primary] = origin + delta;
    }
    for (const std::uint32_t component : members) {
        settlement.settled[component] = initials[component] + delta;
    }
    return settlement;
}

auto settle(display::List& list, Hold& held, Settlement settlement) -> void {
    const display::Rows& rows = list.rows;
    for (const std::uint32_t component : held.increments.keys() | std::views::filter([&rows](std::uint32_t written) { return !display::is_locked(rows, written); })) {
        const bool asked = component == settlement.primary || (held.drag && std::ranges::contains(held.drag->order, component));
        display::track(list, component, settlement.settled[component], (asked ? settlement.requested : settlement.settled)[component]);
    }
    const auto step = [&rows](std::uint32_t component, double value) {
        const rasm_rhino_component& row = rows.components[component];
        return row.increment > 0.0 ? std::lround((value - row.origin) / row.increment) : std::lround(value);
    };
    const id<NSHapticFeedbackPerformer> performer = NSHapticFeedbackManager.defaultPerformer;
    if (held.drag && settlement.capture && (!held.drag->capture || held.drag->capture->name != settlement.capture->name)) {
        [performer performFeedbackPattern:NSHapticFeedbackPatternAlignment performanceTime:NSHapticFeedbackPerformanceTimeDefault];
    }
    if ((settlement.clamped && !(held.drag && held.drag->clamped)) || std::ranges::any_of(held.increments.keys(), [&](std::uint32_t component) {
            const rasm_rhino_format& format = rows.formats[rows.components[component].format];
            return (format.kind == rasm_rhino_format_kind_item || (format.kind == rasm_rhino_format_kind_number && format.digits == 0))
                   && step(component, settlement.currents[component]) != step(component, settlement.settled[component]);
        })) {
        [performer performFeedbackPattern:NSHapticFeedbackPatternLevelChange performanceTime:NSHapticFeedbackPerformanceTimeDefault];
    }
    if (held.drag) {
        held.drag->capture = std::move(settlement.capture);
        held.drag->clamped = settlement.clamped;
    }
    held.lowering.mark();
}

auto follow_pointer(display::List& list, display::Evaluation& evaluation, Hold& held, Drag& drag, const CRhinoViewport& viewport, const Pointer& pointer) -> void {
    const display::Rows& rows = list.rows;
    const display::Reader reader{list, evaluation, drag.part};
    const display::Reader base{drag.base, drag.base.evaluations.front(), drag.part};
    const rasm_rhino_part& row = reader.row();
    const std::optional<const CRhinoDoc&> document = borrowed<const CRhinoDoc>(CRhinoDoc::FromRuntimeSerialNumber(held.document));
    const ON_3dPoint point = pointer.snap.transform([&](const CRhinoSnapEvent& event) { return closest(drag.settings, event.m_snap___point, viewport); }).value_or(pointer.point);
    const auto rolling = [&viewport, &evaluation](const ON_3dPoint& place) {
        const ON_3dPoint pixel = evaluation.screen * place;
        return viewport.MouseTrackballVector(static_cast<int>(std::lround(pixel.x * evaluation.dpi)), static_cast<int>(std::lround(pixel.y * evaluation.dpi)));
    };
    const std::optional<std::array<ON_3dVector, 2>> trackball = row.frame_kind == rasm_rhino_frame_kind_screen ? std::nullopt : std::optional{std::array{rolling(drag.sampled), rolling(point)}};
    drag.geared = row.frame_kind == rasm_rhino_frame_kind_screen || row.frame_kind == rasm_rhino_frame_kind_facing ? drag.geared + ((point - drag.sampled) * gear_of(pointer.modifiers)) : point;
    drag.sampled = point;
    const std::vector<double> currents = currents_of(list, held, drag);
    Settlement settlement{
        .initials = values_of(drag.base, &display::Value::current),
        .currents = currents,
        .requested = currents,
        .settled = currents,
        .capture = pointer.snap.transform([&](const CRhinoSnapEvent& event) { return Capture{.at = point, .name = ON_wString{RhinoApp().OsnapName(event.m_snap_mode)}}; }),
        .primary = row.step.count != 0U ? row.step.first
                   : drag.order.empty() ? held.increments.keys().front()
                                        : drag.order.front(),
    };
    if (pointer.typed) {
        settlement.requested[settlement.primary] = *pointer.typed;
    } else {
        settlement.requested = invert(base, Sample{.pointer = drag.geared, .start = drag.start, .base = drag.settings.base, .ray = pointer.ray, .trackball = trackball}, settlement.initials, currents);
    }
    const ON_3dPoint anchor = placement_of(base, settlement.initials).Inverse() * drag.start;
    for (const std::uint32_t component : pointer.typed ? std::span<const std::uint32_t>{&settlement.primary, 1U} : std::span<const std::uint32_t>{drag.order}) {
        const ON_Interval limit = limit_of(list, evaluation, held, component);
        const double asked = settlement.requested[component];
        const double inside = std::clamp(asked, limit.Min(), limit.Max());
        settlement.clamped = settlement.clamped || !limit.Includes(asked);
        settlement.settled[component] = inside;
        if (pointer.typed || pointer.snap) {
            continue;
        }
        const std::optional<Magnet> pulled = attract(reader, base, component, settlement.settled, limit, point, anchor, document);
        settlement.settled[component] = pulled ? pulled->value : std::clamp(round_to(rows.components[component], held.increments.find(component)->second, inside), limit.Min(), limit.Max());
        if (pulled) {
            settlement.capture = Capture{.at = placement_of(base, settlement.settled) * anchor, .name = pulled->name};
        }
    }
    const rasm_rhino_range pressure = drag_of(rows, drag.part)->pressure;
    const std::optional<double> pressed = pressure.count == 0U ? std::nullopt : pointer.pressure.and_then([&](double force) {
        const rasm_rhino_component& gripped = rows.components[pressure.first];
        return display::value_at(std::bit_cast<ON_Interval>(gripped.range), magic_enum::enum_flags_test(gripped.flags, rasm_rhino_component_flags_logarithmic), std::clamp(force, 0.0, 1.0));
    });
    if (pressed) {
        settlement.settled[pressure.first] = *pressed;
        settlement.requested[pressure.first] = *pressed;
    }
    settle(list, held, joined(list, evaluation, held, std::move(settlement)));
}

auto shift_of(const display::List& list, const Hold& held, Drag& drag) -> ON_Xform {
    const display::Reader reader{drag.base, drag.base.evaluations.front(), drag.part};
    return ON_Xform{placement_of(reader, currents_of(list, held, drag)) * placement_of(reader, values_of(drag.base, &display::Value::current)).Inverse()};
}

auto pointer_evaluation(display::List& list, const Hold& held, const CRhinoViewport& viewport, const Pointer& pointer) -> std::expected<std::reference_wrapper<display::Evaluation>, Refusal> {
    return require(drag_of(list.rows, held.part()).has_value(), Refusal::declined).and_then([&] { return evaluation_at(list, viewport, pointer.at); });
}

auto require_hold(const display::Rows& rows, const Hold& held, std::uint32_t component) -> std::expected<void, Refusal> {
    return require(held.increments.contains(component) && !display::is_locked(rows, component), Refusal::declined);
}

auto assign(display::List& list, display::Evaluation& evaluation, Hold& held, std::uint32_t component, double value) -> void {
    const ON_Interval limit = limit_of(list, evaluation, held, component);
    const std::vector<double> currents = values_of(list, &display::Value::current);
    Settlement settlement{
        .initials = values_of(list, &display::Value::initial),
        .currents = currents,
        .requested = currents,
        .settled = currents,
        .primary = component,
        .clamped = !limit.Includes(value),
    };
    settlement.requested[component] = value;
    settlement.settled[component] = std::clamp(value, limit.Min(), limit.Max());
    settle(list, held, joined(list, evaluation, held, std::move(settlement)));
}

}

// --- [VALUES]

auto press(const std::shared_ptr<display::List>& list, std::uint32_t part, const CRhinoViewport& viewport, const Pointer& pointer, std::uint32_t document) -> std::expected<Hold, Refusal> {
    display::List& target = *list;
    const display::Rows& rows = target.rows;
    if (part >= rows.parts.size()) {
        return std::unexpected{Refusal::out_of_range};
    }
    const rasm_rhino_part& row = rows.parts[part];
    std::vector<std::uint32_t> components;
    std::ranges::set_union(rows.facts[part].writes, display::indices_of(row.step), std::back_inserter(components));
    return require(!magic_enum::enum_flags_test(row.flags, rasm_rhino_part_flags_disabled) && !magic_enum::enum_flags_test(rows.presence, rasm_rhino_presence_flags_disabled)
                       && !std::ranges::all_of(components, [&rows](std::uint32_t component) { return display::is_locked(rows, component); }),
                   Refusal::declined)
        .and_then([&] { return evaluation_at(target, viewport, pointer.at); })
        .and_then([&](display::Evaluation& evaluation) {
            const display::Reader reader{target, evaluation, part};
            const ON_Xform motions = outer_of(reader, values_of(target, &display::Value::current));
            return settings_of(reader, motions * framing_of(reader), motions, pointer.point, document).transform([&](Settings settings) {
                std::flat_map<std::uint32_t, double> increments = components
                                                                  | std::views::transform([&](std::uint32_t component) { return std::pair{component, increment_of(reader, component)}; })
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
                    .lowering = Lowering{list},
                    .increments = std::move(increments),
                    .drag =
                        Drag{
                            .settings = std::move(settings),
                            .base = std::move(base),
                            .order = drag_slice(rows, part, rows.motions, &rasm_rhino_drag::motions)
                                     | std::views::transform([](const rasm_rhino_motion& motion) { return display::indices_of(motion.components); })
                                     | std::views::join
                                     | std::ranges::to<std::vector>(),
                            .start = pointer.point,
                            .sampled = pointer.point,
                            .geared = pointer.point,
                            .part = part,
                        },
                    .document = document,
                };
            });
        });
}

auto press(const std::shared_ptr<display::List>& list, std::span<const std::uint32_t> components, std::uint32_t document) -> std::expected<Hold, Refusal> {
    const display::Rows& rows = list->rows;
    return require(std::ranges::all_of(components, [&rows](std::uint32_t component) { return component < rows.components.size(); }), Refusal::out_of_range)
        .and_then([&] { return require(!std::ranges::all_of(components, [&rows](std::uint32_t component) { return display::is_locked(rows, component); }), Refusal::declined); })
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
        follow_pointer(list, *evaluation, held, *held.drag, viewport, pointer);
    }
}

auto apply_move(display::List& list, Hold& held, const CRhinoViewport& viewport, const Pointer& pointer) -> std::expected<ON_Xform, Refusal> {
    return pointer_evaluation(list, held, viewport, pointer).transform([&](display::Evaluation& evaluation) {
        follow_pointer(list, evaluation, held, *held.drag, viewport, pointer);
        return shift_of(list, held, *held.drag);
    });
}

auto move(display::List& list, Hold& held, std::uint32_t component, double value, display::Clock::time_point now) -> void {
    if (require_hold(list.rows, held, component)) {
        assign(list, display::viewless(list, now), held, component, value);
    }
}

auto apply_move(display::List& list, Hold& held, std::uint32_t component, double value, display::Clock::time_point now) -> std::expected<void, Refusal> {
    return require_hold(list.rows, held, component).transform([&] { assign(list, display::viewless(list, now), held, component, value); });
}

auto step_value(const display::List& list, std::uint32_t component, double value, double steps) -> double {
    const rasm_rhino_component& row = list.rows.components[component];
    const auto range = std::bit_cast<ON_Interval>(row.range);
    return std::clamp(round_to(row,
                               row.increment,
                               magic_enum::enum_flags_test(row.flags, rasm_rhino_component_flags_logarithmic) ? value * std::pow((row.range.t0 + row.increment) / row.range.t0, steps)
                                                                                                              : value + (steps * row.increment)),
                      range.Min(),
                      range.Max());
}

auto increments_across(const display::List& list, std::uint32_t component) -> double {
    const rasm_rhino_component& row = list.rows.components[component];
    const auto soft = std::bit_cast<ON_Interval>(row.soft);
    const ON_Interval shown = soft.IsInterval() ? soft : std::bit_cast<ON_Interval>(row.range);
    const double across = magic_enum::enum_flags_test(row.flags, rasm_rhino_component_flags_logarithmic) ? std::log(shown.Max() / shown.Min()) / std::log((row.range.t0 + row.increment) / row.range.t0)
                                                                                                         : (shown.Max() - shown.Min()) / row.increment;
    return std::isfinite(across) && across > 0.0 ? across : 0.0;
}

auto rest_of(const display::List& list, std::uint32_t component) -> std::optional<double> {
    const std::span<const rasm_rhino_scalar> rest = display::slice(list.rows.scalars, list.rows.components[component].rest);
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
    const auto flag = [mask = settings.flags](rasm_rhino_drag_flags bit) { return magic_enum::enum_flags_test(mask, bit); };
    const auto permits = [&flag](rasm_rhino_drag_flags bit) -> BOOL32 { return flag(bit) ? TRUE : FALSE; };
    auto* const xform = dynamic_cast<CRhinoGetXform*>(&getter);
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
    settings.constraint.visit(Overloaded{
        [&grip](const ON_Line& line) { grip.Constrain(line); },
        [&grip](const ON_Arc& arc) { grip.Constrain(arc); },
        [&grip](const ON_Circle& circle) { grip.Constrain(circle); },
        [&grip](const Geometric& geometric) {
            if (const auto curve = display::cast<ON_Curve>(geometric.geometry)) {
                grip.Constrain(curve->get());
            }
        },
        [](const auto&) {},
    });
    grip.PermitObjectSnap(magic_enum::enum_flags_test(settings.flags, rasm_rhino_drag_flags_object_snap));
    grip.AddSnapPoints(static_cast<int>(settings.snap_points.size()), settings.snap_points.data());
}

}
