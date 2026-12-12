#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <utility>

#include "rhino/core/decoding.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/rulers.hpp"
#include "rhino/interactive/scene/screen.hpp"

namespace rasm::rhino::scene {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PICKING]

auto nearer(std::optional<Pick_sample> left, std::optional<Pick_sample> right) noexcept -> std::optional<Pick_sample> { return right && (!left || right->precedes(*left)) ? right : left; }

auto nearest_of(std::ranges::input_range auto&& elements, auto sample) -> std::optional<Pick_sample> {
    return std::ranges::fold_left(elements, std::optional<Pick_sample>{}, [&](std::optional<Pick_sample> nearest, const auto& element) { return nearer(nearest, sample(element)); });
}

auto curve_hit(const CRhinoPickContext& context, const ON_NurbsCurve& curve) -> std::optional<Pick_sample> {
    Pick_sample hit;
    double parameter = 0.0;
    return context.PickNurbsCurve(curve, &parameter, &hit.depth, &hit.distance) ? std::optional{Pick_sample{.distance = hit.distance, .depth = hit.depth, .point = curve.PointAt(parameter)}}
                                                                                : std::nullopt;
}

auto point_hit(const CRhinoPickContext& context, const ON_3dPoint& point) -> std::optional<Pick_sample> {
    Pick_sample hit{.point = point};
    return context.PickPoint(point, &hit.depth, &hit.distance) ? std::optional{hit} : std::nullopt;
}

auto fill_hit(const CRhinoPickContext& context, const Primitive_cache& built) -> std::optional<Pick_sample> {
    double along = 0.0;
    const auto inside_fill = [&] {
        const ON_3dPoint point = context.m_pick_line.PointAt(along);
        const auto inside = [&](const Stroke& stroke) { return RhinoPointInPlanarClosedCurve(point, *stroke.curve, built.fill->Plane(), ON_ZERO_TOLERANCE) == 1; };
        return inside(built.strokes.front()) && std::ranges::none_of(built.strokes | std::views::drop(1), inside) ? point_hit(context, point) : std::nullopt;
    };
    return built.fill && !built.strokes.empty() && context.m_pick_style != CRhinoPickContext::window_pick && ON_Intersect(context.m_pick_line, built.fill->Plane(), &along) ? inside_fill()
                                                                                                                                                                            : std::nullopt;
}

auto pick_geometry(const CRhinoPickContext& context, const Geometry& geometry, const Primitive_cache& built) -> std::optional<Pick_sample> {
    Pick_sample hit;
    const auto picked = [&hit](bool held) { return held ? std::optional{hit} : std::nullopt; };
    return built.form ? nearest_of(built.edges, [&context](const ON_NurbsCurve& edge) { return curve_hit(context, edge); })
                      : geometry.visit(Overloaded{
                            [&](const std::shared_ptr<const ON_PointCloud>& cloud) -> std::optional<Pick_sample> {
                                int index = -1;
                                const bool found = context.PickPointCloud(cloud->m_P.Count(), cloud->m_P.Array(), &index, &hit.depth, &hit.distance);
                                hit.point = index >= 0 && index < cloud->m_P.Count() ? std::optional{cloud->m_P[index]} : std::nullopt;
                                return picked(found);
                            },
                            [&](const std::shared_ptr<const ON_Mesh>& mesh) {
                                ON_3dPoint point = ON_3dPoint::UnsetPoint;
                                const bool found = context.PickMesh(mesh.get(), 1, &point, nullptr, nullptr, &hit.depth, &hit.distance, nullptr, nullptr);
                                hit.point = point.IsValid() ? std::optional{point} : std::nullopt;
                                return picked(found);
                            },
                            [&](const std::shared_ptr<const ON_SubD>& subd) {
                                ON_SimpleArray<ON_SubDComponentPoint> points;
                                context.PickSubD(ON_SubDMeshFragmentIterator{*subd}, CRhinoSubDPickSettings::Defaults, points);
                                return nearest_of(points, [](const ON_SubDComponentPoint& point) {
                                    const ON_PickPoint& pick = point.m_pick_point;
                                    return pick.IsSet() ? std::optional{Pick_sample{.distance = pick.m_distance, .depth = pick.m_depth, .point = pick.m_point}} : std::nullopt;
                                });
                            },
                            [&](const std::shared_ptr<const ON_Annotation>& annotation) { return picked(context.PickBox(annotation->BoundingBox())); },
                            [&](const std::shared_ptr<const ON_TextDot>& dot) { return point_hit(context, dot->CenterPoint()); },
                            [&](const std::shared_ptr<const ON_Light>& light) {
                                ON_3dPoint point = ON_3dPoint::UnsetPoint;
                                const bool found = context.PickLight(*light, point, &hit.depth, &hit.distance);
                                hit.point = point.IsValid() ? std::optional{point} : std::nullopt;
                                return picked(found);
                            },
                            [&](const std::shared_ptr<const ON_NurbsCage>& cage) {
                                const std::array counts{cage->CVCount(0), cage->CVCount(1), cage->CVCount(2)};
                                const auto vertex = [&cage](const std::array<int, 3>& index) {
                                    ON_3dPoint point;
                                    return cage->GetCV(index[0], index[1], index[2], point) ? point : ON_3dPoint::UnsetPoint;
                                };
                                return nearest_of(std::views::indices(cage->CVCount() * 3), [&](int edge) {
                                    const int at = edge / 3;
                                    const auto axis = static_cast<std::size_t>(edge % 3);
                                    const std::array from{at / (counts[1] * counts[2]), (at / counts[2]) % counts[1], at % counts[2]};
                                    std::array<int, 3> to = from;
                                    to[axis] += 1;
                                    const auto line_hit = [&] {
                                        const ON_Line line{vertex(from), vertex(to)};
                                        double parameter = 0.0;
                                        const bool found = context.PickLine(line, &parameter, &hit.depth, &hit.distance);
                                        hit.point = line.PointAt(parameter);
                                        return picked(found);
                                    };
                                    return to[axis] < counts[axis] ? line_hit() : std::nullopt;
                                });
                            },
                            [](const auto&) { return std::optional<Pick_sample>{}; },
                        });
}

// --- [SNAPPING]

auto snap_event_at(const CRhinoObject& object, const CRhinoSnapContext& context, const ON_3dPoint& point, CRhinoAppSettings::osnap_mode mode) -> CRhinoSnapEvent {
    CRhinoSnapEvent found;
    found.m_objref = CRhinoObjRef{&object};
    found.m_snap_mode = mode;
    found.m_near_point = point;
    found.m_snap___point = point;
    context.GetSnapDepth(point, &found.m_snap_depth, &found.m_snap_distance);
    found.m_near_depth = found.m_snap_depth;
    found.m_near_distance = found.m_snap_distance;
    return found;
}

auto add_intersections(const CRhinoObject& object, const ON_NurbsCurve& curve, const CRhinoSnapContext& local, const CRhinoSnapContext& world) -> void {
    const int maximum = RhMaxIntSnapCandidateCount();
    const auto spans = std::views::indices(curve.CVCount() - curve.Order() + 1) | std::views::take_while([&](int) { return world.m_int_snap_candidates.Count() < maximum; });
    std::ranges::for_each(spans, [&](int span) {
        CRhinoIntSnapCandidate candidate;
        double parameter = 0.0;
        const bool close =
            curve.ConvertSpanToBezier(span, candidate.m_bez) && local.SnapToBBox(candidate.m_bez.BoundingBox()) && local.NearSnapToBezier(candidate.m_bez, &parameter, local.m_bCheckVisibility);
        const auto append = [&](const ON_3dPoint& point) {
            candidate.m_b2w = local.m_object_to_world;
            candidate.m_near_snap_xform = local.m_near_snap_xform;
            const ON_3dPoint placed = candidate.m_b2w * point;
            candidate.m_event = snap_event_at(object, world, placed, CRhinoAppSettings::os_near);
            candidate.m_event.m_near_t = parameter;
            candidate.m_event.m_snap_t = parameter;
            candidate.m_tanline = ON_Line{placed, placed + candidate.m_b2w * candidate.m_bez.TangentAt(parameter)};
            candidate.m_bCheckVisibility = local.m_bCheckVisibility;
            const_cast<ON_ClassArray<CRhinoIntSnapCandidate>&>(world.m_int_snap_candidates).Append(candidate);
        };
        std::ranges::for_each(close ? std::optional{candidate.m_bez.PointAt(parameter)} : std::nullopt, append);
    });
}

auto snap_primitive(const Reader& reader, std::uint32_t primitive, const CRhinoObject& object, const CRhinoSnapContext& local, const CRhinoSnapContext& world, CRhinoSnapEvent& event) -> bool {
    const Primitive_cache& built = reader.cache(primitive);
    const auto traced = [&](const ON_NurbsCurve& curve) {
        const auto intersection = (local.m_snap_mode & CRhinoAppSettings::os_intersection) != 0U ? std::optional<const ON_NurbsCurve&>{curve} : std::nullopt;
        std::ranges::for_each(intersection, [&](const ON_NurbsCurve& n) { add_intersections(object, n, local, world); });
        return RhinoSnapToNurbsCurve(&object, curve, local, event);
    };
    const auto bounds = [&](const Stroke& stroke) { return stroke.nurbs && local.SnapToBBox(stroke.bounds) && traced(*stroke.nurbs); };
    const auto edges = [&](const ON_NurbsCurve& curve) { return local.SnapToBBox(curve.BoundingBox()) && traced(curve); };
    const auto placed = [&] {
        return reader.rows().primitives[primitive].shape.visit(Overloaded{
            [&](const rasm_rhino_place& point) {
                const ON_3dPoint at = place_of(reader, point);
                return (local.m_snap_mode & CRhinoAppSettings::os_point) != 0U && local.SnapToPoint(at, local.m_bCheckVisibility)
                       && event.CompareAndUpdate(snap_event_at(object, local, at, CRhinoAppSettings::os_point));
            },
            [&](const rasm_rhino_shape& shape) { return RhCheckObjectSnapPoints(snaps_of(shape), local, event, std::bit_cast<ON_Xform>(shape.unit)); },
            [](const auto&) { return false; },
        });
    };
    const bool strokes = std::ranges::count_if(built.strokes, bounds) != 0;
    const bool edged = std::ranges::count_if(built.edges, edges) != 0;
    return placed() || strokes || edged;
}

}

// --- [PRIMITIVES]

auto bounds_of(const Reader& reader, std::uint32_t primitive) -> ON_BoundingBox {
    const Primitive_cache& built = reader.cache(primitive);
    const auto drawn = [&built](ON_BoundingBox box) {
        std::ranges::for_each(built.fill, [&box](const ON_Hatch& hatch) { hatch.GetBoundingBox(box, true); });
        std::ranges::for_each(built.strokes, [&box](const Stroke& stroke) { box.Union(stroke.bounds); });
        return box;
    };
    const auto at = [&](const rasm_rhino_place& place) {
        const ON_3dPoint point = place_of(reader, place);
        return drawn(ON_BoundingBox{point, point});
    };
    return reader.rows().primitives[primitive].shape.visit(Overloaded{
        [&](const rasm_rhino_geometry_primitive& geometry) { return drawn(reader.rows().geometries[geometry.geometry].visit([](const auto& held) { return held->BoundingBox(); })); },
        [&](const rasm_rhino_place& point) { return at(point); },
        [&](const rasm_rhino_label& label) { return at(label.at); },
        [&](const rasm_rhino_image& image) { return at(image.at); },
        [&](const rasm_rhino_uuid& item) {
            return drawn(object_of(document_of(reader.evaluation()), item).transform([](const CRhinoObject& object) { return object.BoundingBox(); }).value_or(ON_BoundingBox::EmptyBoundingBox));
        },
        [&](const auto&) { return drawn(ON_BoundingBox::EmptyBoundingBox); },
    });
}

auto pick_sample(const Reader& reader,
    std::uint32_t primitive,
    const CRhinoPickContext& context,
    const ON_Xform& placed,
    const std::optional<ON_Xform>& device,
    std::optional<ON_2dPoint> pointer,
    double pick_radius) -> std::optional<Pick_sample> {
    const Primitive_cache& built = reader.cache(primitive);
    const auto traced = [&] {
        const auto strokes = nearest_of(built.strokes, [&](const Stroke& stroke) { return stroke.nurbs.and_then([&](const ON_NurbsCurve& curve) { return curve_hit(context, curve); }); });
        return nearer(fill_hit(context, built), strokes);
    };
    const auto reached = [&](const ON_BoundingBox& box) -> std::optional<Pick_sample> {
        const double distance = box.MinimumDistanceTo(ON_3dPoint{*pointer});
        return box.IsValid() && distance <= pick_radius ? std::optional{Pick_sample{.distance = distance / pick_radius}} : std::nullopt;
    };
    return reader.rows().primitives[primitive].shape.visit(Overloaded{
        [&](const rasm_rhino_geometry_primitive& geometry) { return nearer(traced(), pick_geometry(context, reader.rows().geometries[geometry.geometry], built)); },
        [&](const rasm_rhino_place& point) { return point_hit(context, place_of(reader, point)); },
        [&](const rasm_rhino_label&) { return pointer ? nearest_of(accepted_labels(reader, primitive), [&](const Candidate& candidate) { return reached(candidate.anchor.box); }) : std::nullopt; },
        [&](const rasm_rhino_image& image) { return pointer && device ? reached(image_box_of(reader, image, *device * placed)) : point_hit(context, place_of(reader, image.at)); },
        [&](const rasm_rhino_uuid& item) {
            CRhinoObjRefArray hits;
            return object_of(document_of(reader.evaluation()), item).and_then([&](const CRhinoObject& object) {
                const bool found = object.Pick(context, hits) > 0;
                return found ? nearest_of(hits,
                                   [](const CRhinoObjRef& reference) {
                                       ON_3dPoint point;
                                       const bool has_point = reference.SelectionPoint(point);
                                       return std::optional{
                                           Pick_sample{.distance = reference.SelectionDistance(), .depth = reference.SelectionDepth(), .point = has_point ? std::optional{point} : std::nullopt}};
                                   })
                             : std::nullopt;
            });
        },
        [&](const auto&) { return traced(); },
    });
}

auto snap_parts(const Reader& reader, const CRhinoObject& object, const CRhinoSnapContext& context, CRhinoSnapEvent& event, const ON_Xform& placed) -> bool {
    const auto checked = [&](const CRhinoSnapContext& local) {
        CRhinoSnapEvent candidate;
        const auto nearby = [&](std::uint32_t primitive) { return local.SnapToBBox(bounds_of(reader, primitive)) && snap_primitive(reader, primitive, object, local, context, candidate); };
        const bool hit = std::ranges::count_if(indices_of(reader.row().primitives), nearby) != 0;
        const auto updated = [&] {
            candidate.m_near_point = placed * candidate.m_near_point;
            candidate.m_snap___point = placed * candidate.m_snap___point;
            candidate.m_objref = candidate.m_objref.Object() == nullptr ? CRhinoObjRef{&object} : candidate.m_objref;
            candidate.m_objref.SetSelectionPoint(candidate.m_snap___point);
            return event.CompareAndUpdate(candidate, placed.IsIdentity() ? nullptr : &placed);
        };
        return hit && updated();
    };
    const auto transformed = [&] {
        CRhinoSnapContext local = context;
        local.m_int_snap_candidates.Empty();
        return local.TransformSnapContext(placed, placed.Inverse()) && checked(local);
    };
    return placed.IsIdentity() ? checked(context) : transformed();
}

}
