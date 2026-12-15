#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>

#include "rhino/core/decoding.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/rulers.hpp"
#include "rhino/interactive/scene/screen.hpp"

namespace rasm::rhino::scene {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Mesh_pick : std::uint8_t { wireframe, shaded };

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PICKING]

auto pick_sequence(std::ranges::forward_range auto&& elements, const CRhinoPickContext& context, auto sample) -> std::optional<Pick_sample> {
    const auto hit = [&](const auto& element) { return sample(element).has_value(); };
    const auto enclosed = [&] {
        const bool window = context.m_pick_style == CRhinoPickContext::window_pick;
        const bool found = window ? !std::ranges::empty(elements) && std::ranges::all_of(elements, hit) : std::ranges::any_of(elements, hit);
        return found ? std::optional{Pick_sample{}} : std::nullopt;
    };
    return context.m_pick_style == CRhinoPickContext::point_pick ? nearest_of(elements, sample) : enclosed();
}

auto placed_context(const CRhinoPickContext& original, const ON_Xform& placed) -> std::optional<CRhinoPickContext> {
    CRhinoPickContext local = original;
    ON_Xform inverse = placed;
    const auto finish = [&] {
        std::ranges::for_each(
            std::span{local.m_pick_region.m_clip_plane}.first(static_cast<std::size_t>(local.m_pick_region.m_clip_plane_count)), [&inverse](ON_PlaneEquation& plane) { plane.Transform(inverse); });
        local.m_bSetClippingPlanes = false;
        local.m_model_xform = original.m_bModelXformIsIdentity ? placed : original.m_model_xform * placed;
        local.m_bModelXformIsIdentity = local.m_model_xform.IsIdentity();
        local.m_model_xform_det = local.m_model_xform.Determinant();
        return std::move(local);
    };
    return inverse.IsValid() && inverse.Invert() && local.m_pick_line.Transform(inverse) && local.m_pick_region.SetObjectToClipTransformation(local.m_pick_region.ObjectToClipTransformation() * placed)
               ? std::optional{finish()}
               : std::nullopt;
}

auto curve_hit(const CRhinoPickContext& context, const ON_NurbsCurve& curve) -> std::optional<Pick_sample> {
    Pick_sample hit;
    double parameter = ON_UNSET_VALUE;
    const bool found = context.PickNurbsCurve(curve, &parameter, &hit.selection_depth, &hit.distance);
    const bool located = found && context.m_pick_style == CRhinoPickContext::point_pick && ON_IsValid(parameter);
    hit.point = located ? std::optional{curve.PointAt(parameter)} : std::nullopt;
    return found ? std::optional{hit} : std::nullopt;
}

auto point_hit(const CRhinoPickContext& context, const ON_3dPoint& point, const ON_Xform& placed = ON_Xform::IdentityTransformation) -> std::optional<Pick_sample> {
    Pick_sample hit{.point = point};
    return context.PickPoint(placed * point, &hit.selection_depth, &hit.distance) ? std::optional{hit} : std::nullopt;
}

auto mesh_hit(const CRhinoPickContext& context, const ON_Mesh& mesh, Mesh_pick style) -> std::optional<Pick_sample> {
    Pick_sample hit;
    ON_3dPoint point = ON_3dPoint::UnsetPoint;
    const bool found = context.PickMesh(&mesh, std::to_underlying(style), &point, nullptr, nullptr, &hit.selection_depth, &hit.distance, nullptr, nullptr);
    hit.point = point.IsValid() ? std::optional{point} : std::nullopt;
    return found ? std::optional{hit} : std::nullopt;
}

auto fill_hit(const CRhinoPickContext& context, const Primitive_cache& built) -> std::optional<Pick_sample> {
    const auto inside_fill = [&](const ON_Hatch& hatch) -> std::optional<Pick_sample> {
        const ON_Plane& plane = hatch.Plane();
        double along = 0.0;
        const auto point = ON_Intersect(context.m_pick_line, plane, &along) && ON_Interval::ZeroToOne.Includes(along) ? std::optional{context.m_pick_line.PointAt(along)} : std::nullopt;
        return point.and_then([&](const ON_3dPoint& plane_point) {
            ON_3dPoint local{0.0, 0.0, 0.0};
            const auto covers = [&](int winding, int index) {
                const ON_HatchLoop* const loop = hatch.Loop(index);
                const ON_Curve* const curve = loop == nullptr ? nullptr : loop->Curve();
                const int contains = curve == nullptr ? 0 : RhinoPointInPlanarClosedCurve(local, *curve, ON_xy_plane, ON_ZERO_TOLERANCE);
                return contains > 0 ? winding + (loop->Type() == ON_HatchLoop::ltOuter ? 1 : -1) : winding;
            };
            return plane.ClosestPointTo(plane_point, &local.x, &local.y) && std::ranges::fold_left(std::views::indices(hatch.LoopCount()), 0, covers) > 0 ? point_hit(context, plane_point)
                                                                                                                                                          : std::nullopt;
        });
    };
    return context.m_pick_style == CRhinoPickContext::window_pick ? std::nullopt : borrowed(built.fill.get()).and_then(inside_fill);
}

auto pick_geometry(const CRhinoPickContext& context, const Geometry& geometry) -> std::optional<Pick_sample> {
    Pick_sample hit;
    const auto picked = [&hit](bool held) { return held ? std::optional{hit} : std::nullopt; };
    const bool window = context.m_pick_style == CRhinoPickContext::window_pick;
    return geometry.visit(Overloaded{[&](const std::shared_ptr<const ON_PointCloud>& cloud) -> std::optional<Pick_sample> {
                                         int index = -1;
                                         const bool found = context.PickPointCloud(cloud->m_P.Count(), cloud->m_P.Array(), &index, &hit.selection_depth, &hit.distance);
                                         hit.point = index >= 0 && index < cloud->m_P.Count() ? std::optional{cloud->m_P[index]} : std::nullopt;
                                         return picked(found);
                                     },
        [&](const std::shared_ptr<const ON_Mesh>& mesh) { return mesh_hit(context, *mesh, context.m_pick_mode == CRhinoPickContext::shaded_pick ? Mesh_pick::shaded : Mesh_pick::wireframe); },
        [&](const std::shared_ptr<const ON_SubD>& subd) {
            ON_SimpleArray<ON_SubDComponentPoint> points;
            const auto settings = window ? CRhinoSubDPickSettings::CreateFromObjectAndGetObjectFilters(*subd, true, true, ON::subd_object, 0U) : CRhinoSubDPickSettings::Defaults;
            const bool found = context.PickSubD(ON_SubDMeshFragmentIterator{*subd}, settings, points) > 0;
            return context.m_pick_style != CRhinoPickContext::point_pick ? picked(found) : nearest_of(points, [](const ON_SubDComponentPoint& point) {
                const ON_PickPoint& pick = point.m_pick_point;
                return pick.IsSet() ? std::optional{Pick_sample{.distance = pick.m_distance, .selection_depth = pick.m_depth, .point = pick.m_point}} : std::nullopt;
            });
        },
        [&](const std::shared_ptr<const ON_Annotation>& annotation) -> std::optional<Pick_sample> {
            const ON_BoundingBox box = annotation->BoundingBox();
            const auto closest = [&] {
                ON_3dPoint point;
                double near = 0.0;
                double far = 0.0;
                return box.GetClosestPoint(context.m_pick_line, point, &near, &far) > 0 ? point_hit(context, point) : std::nullopt;
            };
            bool inside = false;
            const bool found = context.PickBox(box, &inside);
            return context.m_pick_style == CRhinoPickContext::point_pick ? (found ? closest() : std::nullopt) : picked(found && (!window || inside));
        },
        [&](const std::shared_ptr<const ON_TextDot>& dot) { return point_hit(context, dot->CenterPoint()); },
        [&](const std::shared_ptr<const ON_Light>& light) {
            ON_3dPoint point = ON_3dPoint::UnsetPoint;
            const bool found = context.PickLight(*light, point, &hit.selection_depth, &hit.distance);
            hit.point = point.IsValid() ? std::optional{point} : std::nullopt;
            return picked(found);
        },
        [&](const std::shared_ptr<const ON_NurbsCage>& cage) {
            const std::array counts{cage->CVCount(0), cage->CVCount(1), cage->CVCount(2)};
            const auto vertex = [&cage](const std::array<int, 3>& index) -> std::optional<ON_3dPoint> {
                ON_3dPoint point;
                return cage->GetCV(index[0], index[1], index[2], point) && point.IsValid() ? std::optional{point} : std::nullopt;
            };
            const auto index_at = [&](int at) { return std::array{at / counts[2] / counts[1], (at / counts[2]) % counts[1], at % counts[2]}; };
            const auto count = std::ranges::min(counts) > 0 ? static_cast<std::size_t>(std::max(0, cage->CVCount())) : 0U;
            auto edges = std::views::indices(count * counts.size()) | std::views::filter([&](std::size_t edge) {
                const std::size_t axis = edge % counts.size();
                return index_at(static_cast<int>(edge / counts.size()))[axis] + 1 < counts[axis];
            });
            return pick_sequence(edges, context, [&](std::size_t edge) -> std::optional<Pick_sample> {
                const auto from = index_at(static_cast<int>(edge / counts.size()));
                auto to = from;
                ++to[edge % counts.size()];
                const auto start = vertex(from);
                const auto end = vertex(to);
                const auto line_hit = [&] -> std::optional<Pick_sample> {
                    const ON_Line line{*start, *end};
                    double parameter = 0.0;
                    return context.PickLine(line, &parameter, &hit.selection_depth, &hit.distance)
                               ? std::optional{Pick_sample{.distance = hit.distance, .selection_depth = hit.selection_depth, .point = line.PointAt(parameter)}}
                               : std::nullopt;
                };
                return start && end ? line_hit() : std::nullopt;
            });
        },
        [](const auto&) { return std::optional<Pick_sample>{}; }});
}

auto pick_form(const CRhinoPickContext& context, Solid& solid, CRhinoCacheHandle& filled, const Reader& reader) -> std::optional<Pick_sample> {
    const auto wires = [&] { return pick_sequence(solid.edges, context, [&](const ON_NurbsCurve& edge) { return curve_hit(context, edge); }); };
    const auto shaded = [&] {
        const Look look = look_of(reader, reader.evaluation().at);
        const ON_Xform& model = context.m_bModelXformIsIdentity ? ON_Xform::IdentityTransformation : context.m_model_xform;
        const auto faces = [&] {
            return render_form(solid, filled, document_of(reader.evaluation())).and_then([&](const ON_Brep& form) {
                return pick_sequence(form.m_F, context, [&](const ON_BrepFace& face) {
                    return borrowed(face.Mesh(ON::render_mesh)).and_then([&](const ON_Mesh& mesh) { return mesh_hit(context, mesh, Mesh_pick::shaded); });
                });
            });
        };
        const bool painted = solid.material && shades(*solid.material, with_opacity(look.fill, look.opacity), model);
        const bool outlined = visible(with_opacity(look.stroke, look.opacity)) && !solid.edges.empty();
        const auto interior = painted ? faces() : std::nullopt;
        const auto exterior = outlined ? wires() : std::nullopt;
        return context.m_pick_style == CRhinoPickContext::window_pick && painted && outlined ? (exterior ? interior : std::nullopt) : nearer(interior, exterior);
    };
    return context.m_pick_mode == CRhinoPickContext::shaded_pick ? shaded() : wires();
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
    const bool intersects = (local.m_snap_mode & CRhinoAppSettings::os_intersection) != 0U;
    const auto candidate_of = [&](int span) -> std::optional<CRhinoIntSnapCandidate> {
        CRhinoIntSnapCandidate candidate;
        double parameter = 0.0;
        const auto near = [&] {
            const ON_3dPoint placed = local.m_object_to_world * candidate.m_bez.PointAt(parameter);
            candidate.m_b2w = local.m_object_to_world;
            candidate.m_near_snap_xform = local.m_near_snap_xform;
            candidate.m_event = snap_event_at(object, world, placed, CRhinoAppSettings::os_near);
            candidate.m_event.m_near_t = parameter;
            candidate.m_event.m_snap_t = parameter;
            candidate.m_tanline = ON_Line{placed, placed + candidate.m_b2w * candidate.m_bez.TangentAt(parameter)};
            candidate.m_bCheckVisibility = local.m_bCheckVisibility;
            return candidate;
        };
        return curve.ConvertSpanToBezier(span, candidate.m_bez) && local.SnapToBBox(candidate.m_bez.BoundingBox()) && local.NearSnapToBezier(candidate.m_bez, &parameter, local.m_bCheckVisibility)
                   ? std::optional{near()}
                   : std::nullopt;
    };
    const int spans = intersects ? std::max(curve.CVCount() - curve.Order() + 1, 0) : 0;
    auto candidates = std::views::indices(spans) | std::views::transform(candidate_of) | std::views::join | std::views::take(std::max(maximum - world.m_int_snap_candidates.Count(), 0));
    std::ranges::for_each(candidates, [&world](const CRhinoIntSnapCandidate& candidate) { const_cast<ON_ClassArray<CRhinoIntSnapCandidate>&>(world.m_int_snap_candidates).Append(candidate); });
}

auto snap_primitive(const Reader& reader, std::uint32_t primitive, const CRhinoObject& object, const CRhinoSnapContext& local, const CRhinoSnapContext& world, CRhinoSnapEvent& event) -> bool {
    const Primitive_cache& built = reader.cache(primitive);
    const auto traced = [&](const ON_NurbsCurve& curve) {
        add_intersections(object, curve, local, world);
        return RhinoSnapToNurbsCurve(&object, curve, local, event);
    };
    const auto bounds = [&](const Stroke& stroke) { return stroke.nurbs && local.SnapToBBox(stroke.bounds) && traced(*stroke.nurbs); };
    const auto edges = [&](const ON_NurbsCurve& curve) { return local.SnapToBBox(curve.BoundingBox()) && traced(curve); };
    const auto placed = [&] {
        return reader.rows().primitives[primitive].shape.visit(Overloaded{[&](const rasm_rhino_place& point) {
                                                                              const ON_3dPoint at = place_of(reader, point);
                                                                              return (local.m_snap_mode & CRhinoAppSettings::os_point) != 0U && local.SnapToPoint(at, local.m_bCheckVisibility)
                                                                                     && event.CompareAndUpdate(snap_event_at(object, local, at, CRhinoAppSettings::os_point));
                                                                          },
            [&](const rasm_rhino_shape& shape) {
                CRhinoSnapEvent candidate;
                candidate.m_objref = CRhinoObjRef{&object};
                return RhCheckObjectSnapPoints(snaps_of(shape), local, candidate, std::bit_cast<ON_Xform>(shape.unit)) && event.CompareAndUpdate(candidate);
            },
            [](const One_of<rasm_rhino_geometry_primitive, rasm_rhino_sector, rasm_rhino_path, rasm_rhino_ruler, rasm_rhino_label, rasm_rhino_image, rasm_rhino_uuid> auto&) static { return false; }});
    };
    const bool strokes = std::ranges::count_if(built.strokes, bounds) != 0;
    const bool edged = built.solid && std::ranges::count_if(built.solid->edges, edges) != 0;
    return placed() || strokes || edged;
}

}

// --- [PRIMITIVES]

auto Copy_pick::local() -> std::optional<const CRhinoPickContext&> {
    const auto inverted = [&] {
        const std::optional<CRhinoPickContext>& held = moved ? *moved : moved.emplace(placed_context(world, placed));
        return held.transform(std::identity{});
    };
    return placed.IsIdentity() ? std::optional<const CRhinoPickContext&>{world.get()} : inverted();
}

auto bounds_of(const Reader& reader, std::uint32_t primitive) -> ON_BoundingBox {
    const auto with = [&bounds = reader.cache(primitive).bounds](ON_BoundingBox box) {
        box.Union(bounds);
        return box;
    };
    const auto at = [&](const rasm_rhino_place& place) {
        const ON_3dPoint point = place_of(reader, place);
        return with(ON_BoundingBox{point, point});
    };
    return reader.rows().primitives[primitive].shape.visit(Overloaded{[&](const rasm_rhino_place& point) { return at(point); },
        [&](const rasm_rhino_label& label) { return at(label.at); },
        [&](const rasm_rhino_image& image) { return at(image.at); },
        [&](const rasm_rhino_uuid& item) {
            return with(object_of(document_of(reader.evaluation()), item).transform([](const CRhinoObject& object) { return object.BoundingBox(); }).value_or(ON_BoundingBox::EmptyBoundingBox));
        },
        [&](const One_of<rasm_rhino_geometry_primitive, rasm_rhino_sector, rasm_rhino_path, rasm_rhino_ruler, rasm_rhino_shape> auto&) { return with(ON_BoundingBox::EmptyBoundingBox); }});
}

auto pick_sample(const Reader& reader, std::uint32_t primitive, Copy_pick& copy, const std::optional<ON_Xform>& device, std::optional<ON_2dPoint> pointer, double pick_radius)
    -> std::optional<Pick_sample> {
    const CRhinoPickContext& world = copy.world;
    const ON_Xform& placed = copy.placed;
    Primitive_cache& built = reader.cache(primitive);
    const bool region = world.m_pick_style != CRhinoPickContext::point_pick;
    const auto boxed = [&](ON_BoundingBox box) -> std::optional<bool> {
        bool inside = false;
        return box.IsValid() && box.Transform(placed) && world.PickBox(box, &inside) ? std::optional{inside} : std::nullopt;
    };
    const auto traced = [&](const CRhinoPickContext& local) {
        const auto stroke_hit = [&](const Stroke& stroke) { return stroke.nurbs.and_then([&](const ON_NurbsCurve& curve) { return curve_hit(local, curve); }); };
        return nearer(fill_hit(local, built), pick_sequence(built.strokes, local, stroke_hit));
    };
    const auto reached = [&](const ON_BoundingBox& box) -> std::optional<Pick_sample> {
        const double distance = box.IsValid() ? box.MinimumDistanceTo(ON_3dPoint{*pointer}) : std::numeric_limits<double>::infinity();
        return distance <= pick_radius ? std::optional{Pick_sample{.distance = distance / pick_radius}} : std::nullopt;
    };
    const auto near = [&] { return region || boxed(built.bounds).has_value(); };
    const auto sampled = [&] {
        return reader.rows().primitives[primitive].shape.visit(Overloaded{
            [&](const rasm_rhino_geometry_primitive& row) {
                const Geometry& geometry = reader.rows().geometries[row.geometry];
                const bool reachable = geometry.visit(Overloaded{[](const std::shared_ptr<const ON_Light>&) static { return true; }, [&near](const auto&) { return near(); }});
                const auto picked = [&](const CRhinoPickContext& local) {
                    return nearer(traced(local), built.solid && built.solid->form ? pick_form(local, *built.solid, built.filled, reader) : pick_geometry(local, geometry));
                };
                return reachable ? copy.local().and_then(picked) : std::nullopt;
            },
            [&](const rasm_rhino_place& point) { return point_hit(world, place_of(reader, point), placed); },
            [&](const rasm_rhino_label&) { return pointer ? nearest_of(accepted_labels(reader, primitive), [&](const Candidate& candidate) { return reached(candidate.anchor.box); }) : std::nullopt; },
            [&](const rasm_rhino_image& image) { return pointer && device ? reached(image_box_of(reader, image, *device * placed)) : point_hit(world, place_of(reader, image.at), placed); },
            [&](const rasm_rhino_uuid& item) {
                return object_of(document_of(reader.evaluation()), item).and_then([&](const CRhinoObject& object) {
                    const auto sample = [](const CRhinoObjRef& reference) static -> std::optional<Pick_sample> {
                        ON_3dPoint point;
                        return Pick_sample{
                            .distance = reference.SelectionDistance(), .selection_depth = reference.SelectionDepth(), .point = reference.SelectionPoint(point) ? std::optional{point} : std::nullopt};
                    };
                    return copy.local().and_then([&](const CRhinoPickContext& local) {
                        CRhinoObjRefArray hits;
                        return object.Pick(local, hits) > 0 ? nearest_of(hits, sample) : std::nullopt;
                    });
                });
            },
            [&](const One_of<rasm_rhino_sector, rasm_rhino_path, rasm_rhino_ruler, rasm_rhino_shape> auto&) { return near() ? copy.local().and_then(traced) : std::nullopt; }});
    };
    return region ? boxed(bounds_of(reader, primitive)).and_then([&](bool inside) { return inside ? std::optional{Pick_sample{}} : sampled(); }) : sampled();
}

auto snap_parts(const Reader& reader, const CRhinoObject& object, const CRhinoSnapContext& context, CRhinoSnapEvent& event, const ON_Xform& placed) -> bool {
    const auto checked = [&](const CRhinoSnapContext& local) {
        CRhinoSnapEvent candidate;
        const auto nearby = [&](std::uint32_t primitive) { return local.SnapToBBox(bounds_of(reader, primitive)) && snap_primitive(reader, primitive, object, local, context, candidate); };
        const bool hit = std::ranges::count_if(indices_of(reader.row().primitives), nearby) != 0;
        const auto updated = [&] {
            candidate.m_near_point = placed * candidate.m_near_point;
            candidate.m_snap___point = placed * candidate.m_snap___point;
            auto& owner = candidate.m_objref.Object() == nullptr ? (candidate.m_objref = CRhinoObjRef{&object}) : candidate.m_objref;
            owner.SetSelectionPoint(candidate.m_snap___point);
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
