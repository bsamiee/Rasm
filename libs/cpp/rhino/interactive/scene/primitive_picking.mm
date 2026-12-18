#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <flat_set>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/screens.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/geometry.hpp"
#include "rhino/values/identities.h"

namespace rhino::interactive::scene {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Mesh_pick : std::uint8_t { wireframe, shaded };

// --- [MODELS] --------------------------------------------------------------------------

struct Reach {
    Reader reader;
    double pixels;
};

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
    return context.m_pick_style == CRhinoPickContext::window_pick ? std::nullopt : values::borrowed(built.fill.get()).and_then(inside_fill);
}

auto subd_points(const CRhinoPickContext& context, const ON_SubD& subd, const CRhinoSubDPickSettings& settings) -> std::optional<ON_SimpleArray<ON_SubDComponentPoint>> {
    ON_SimpleArray<ON_SubDComponentPoint> points;
    return context.PickSubD(ON_SubDMeshFragmentIterator{subd}, settings, points) > 0U ? std::optional{std::move(points)} : std::nullopt;
}

auto pick_geometry(const CRhinoPickContext& context, const Geometry& geometry, bool faces) -> std::optional<Pick_sample> {
    Pick_sample hit;
    const auto picked = [&hit](bool held) { return held ? std::optional{hit} : std::nullopt; };
    const bool window = context.m_pick_style == CRhinoPickContext::window_pick;
    return geometry.visit(values::Overloaded{
        [&](const std::shared_ptr<const ON_PointCloud>& cloud) -> std::optional<Pick_sample> {
            int index = -1;
            const bool found = context.PickPointCloud(cloud->m_P.Count(), cloud->m_P.Array(), &index, &hit.selection_depth, &hit.distance);
            hit.point = index >= 0 && index < cloud->m_P.Count() ? std::optional{cloud->m_P[index]} : std::nullopt;
            return picked(found);
        },
        [&](const std::shared_ptr<const ON_Mesh>& mesh) { return mesh_hit(context, *mesh, faces || context.m_pick_mode == CRhinoPickContext::shaded_pick ? Mesh_pick::shaded : Mesh_pick::wireframe); },
        [&](const std::shared_ptr<const ON_SubD>& subd) {
            const auto points =
                subd_points(context, *subd, window ? CRhinoSubDPickSettings::CreateFromObjectAndGetObjectFilters(*subd, true, true, ON::subd_object, 0U) : CRhinoSubDPickSettings::Defaults);
            return context.m_pick_style != CRhinoPickContext::point_pick ? picked(points.has_value()) : points.and_then([](const ON_SimpleArray<ON_SubDComponentPoint>& found) {
                return nearest_of(found, [](const ON_SubDComponentPoint& point) {
                    const ON_PickPoint& pick = point.m_pick_point;
                    return pick.IsSet()
                               ? std::optional{Pick_sample{.distance = pick.m_distance, .selection_depth = pick.m_depth, .point = pick.m_point, .component = point.m_component_ptr.ComponentIndex()}}
                               : std::nullopt;
                });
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
        []<values::One_of<ON_Curve, ON_Hatch, ON_Brep, ON_Surface> Built>(const std::shared_ptr<const Built>&) static { return std::optional<Pick_sample>{}; }
    });
}

auto pick_form(const CRhinoPickContext& context, Solid& solid, CRhinoCacheHandle& filled, const Reader& reader, bool faces_only) -> std::optional<Pick_sample> {
    const auto wires = [&] { return pick_sequence(solid.edges, context, [&](const ON_NurbsCurve& edge) { return curve_hit(context, edge); }); };
    const auto shaded = [&] {
        const Look look = look_of(reader, reader.evaluation().at);
        const ON_Xform& model = context.m_bModelXformIsIdentity ? ON_Xform::IdentityTransformation : context.m_model_xform;
        const auto faces = [&] {
            return render_form(solid, filled, document_of(reader.evaluation())).and_then([&](const ON_Brep& form) {
                return pick_sequence(form.m_F, context, [&](const ON_BrepFace& face) {
                    return values::borrowed(face.Mesh(ON::render_mesh)).and_then([&](const ON_Mesh& mesh) { return mesh_hit(context, mesh, Mesh_pick::shaded); });
                });
            });
        };
        const bool painted = solid.material && shades(*solid.material, with_opacity(look.fill, look.opacity), model);
        const bool outlined = visible(with_opacity(look.stroke, look.opacity)) && !solid.edges.empty();
        const auto interior = painted ? faces() : std::nullopt;
        const auto exterior = outlined ? wires() : std::nullopt;
        return context.m_pick_style == CRhinoPickContext::window_pick && painted && outlined ? (exterior ? interior : std::nullopt) : nearer(interior, exterior);
    };
    return faces_only || context.m_pick_mode == CRhinoPickContext::shaded_pick ? shaded() : wires();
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
    const auto with = [&bounds = reader.cache(primitive).bounds](const ON_BoundingBox& box) { return united(box, bounds); };
    const auto at = [&](const rhino_place& place) {
        const ON_3dPoint point = place_of(reader, place);
        return with(ON_BoundingBox{point, point});
    };
    return reader.rows().primitives[primitive].shape.visit(values::Overloaded{
        [&](const rhino_place& point) { return at(point); },
        [&](const rhino_label& label) { return at(label.at); },
        [&](const rhino_image& image) { return at(image.at); },
        [&](const rhino_burst& burst) { return at(burst.at); },
        [&](const rhino_inset& inset) {
            const ON_3dPoint point = inset_anchor(reader, inset);
            return with(ON_BoundingBox{point, point});
        },
        [&](const rhino_field& field) {
            const ON_Plane plane = *values::plane_of(field.plane);
            const std::array corners{plane.PointAt(field.left, field.bottom), plane.PointAt(field.left, field.top), plane.PointAt(field.right, field.bottom), plane.PointAt(field.right, field.top)};
            return with(
                std::ranges::fold_left(corners | std::views::transform([](const ON_3dPoint& corner) static { return ON_BoundingBox{corner, corner}; }), ON_BoundingBox::EmptyBoundingBox, united));
        },
        [&](const rhino_uuid& item) {
            return with(object_of(document_of(reader.evaluation()), item).transform([](const CRhinoObject& object) { return object.BoundingBox(); }).value_or(ON_BoundingBox::EmptyBoundingBox));
        },
        [&](const values::One_of<rhino_geometry_primitive, rhino_sector, rhino_path, rhino_ruler, rhino_shape> auto&) { return with(ON_BoundingBox::EmptyBoundingBox); }
    });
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
    const auto path_hit = [&](const CRhinoPickContext& local) {
        const Look look = look_of(reader, reader.evaluation().at);
        const bool background = built.fill && built.fill->GetGradientType() == ON_GradientType::None && !visible(look.fill) && !visible(look.stroke);
        return background ? fill_hit(local, built).transform([](Pick_sample hit) static {
            hit.background = true;
            return hit;
        })
                          : traced(local);
    };
    const auto reached = [&](const ON_BoundingBox& box) -> std::optional<Pick_sample> {
        const double distance = box.IsValid() ? box.MinimumDistanceTo(ON_3dPoint{*pointer}) : std::numeric_limits<double>::infinity();
        return distance <= pick_radius ? std::optional{Pick_sample{.distance = distance / pick_radius}} : std::nullopt;
    };
    const auto near = [&] { return region || boxed(built.bounds).has_value(); };
    const auto sampled = [&] {
        return reader.rows().primitives[primitive].shape.visit(values::Overloaded{
            [&](const rhino_geometry_primitive& row) {
                const Geometry& geometry = reader.rows().geometries[row.geometry];
                const bool reachable = geometry.visit(values::Overloaded{[](const std::shared_ptr<const ON_Light>&) static { return true; }, [&near](const auto&) { return near(); }});
                const auto picked = [&](const CRhinoPickContext& local) {
                    const auto form = [&](bool faces) {
                        return built.solid && built.solid->form ? pick_form(local, *built.solid, built.filled, reader, faces) : pick_geometry(local, geometry, faces);
                    };
                    switch (row.display) {
                    case rhino_geometry_display_default:
                        return nearer(traced(local), form(false));
                    case rhino_geometry_display_faces:
                        return form(true);
                    case rhino_geometry_display_silhouette:
                        return std::optional<Pick_sample>{};
                    case rhino_geometry_display_edges:
                    case rhino_geometry_display_boundary:
                    case rhino_geometry_display_features:
                        return traced(local);
                    }
                    std::unreachable();
                };
                return reachable ? copy.local().and_then(picked) : std::nullopt;
            },
            [&](const rhino_place& point) { return point_hit(world, place_of(reader, point), placed); },
            [&](const rhino_label&) {
                return pointer ? nearest_of(accepted(reader, primitive, Claim::label), [&](const Candidate& candidate) { return reached(candidate.anchor.box); }) : std::nullopt;
            },
            [&](const rhino_burst& burst) { return point_hit(world, place_of(reader, burst.at), placed); },
            [&](const rhino_field& field) -> std::optional<Pick_sample> {
                return copy.local().and_then([&](const CRhinoPickContext& local) -> std::optional<Pick_sample> {
                    const ON_Plane plane = *values::plane_of(field.plane);
                    double along{};
                    const auto hit_plane = [&] -> std::optional<Pick_sample> {
                        ON_2dPoint uv{};
                        const ON_3dPoint point = local.m_pick_line.PointAt(along);
                        return plane.ClosestPointTo(point, &uv.x, &uv.y) && ON_Interval{field.left, field.right}.Includes(uv.x) && ON_Interval{field.bottom, field.top}.Includes(uv.y)
                                   ? point_hit(world, point, placed)
                                   : std::nullopt;
                    };
                    return ON_Intersect(local.m_pick_line, plane, &along) && ON_Interval::ZeroToOne.Includes(along) ? hit_plane() : std::nullopt;
                });
            },
            [&](const rhino_inset& inset) -> std::optional<Pick_sample> {
                return pointer ? nearest_of(accepted(reader, primitive, Claim::inset),
                                     [&](const Candidate& candidate) {
                                         const double radius = 0.5 * candidate.anchor.box.Diagonal().x;
                                         const ON_Xform transform = reader.placement().frame.sized * copy_of(reader.placement(), candidate.run);
                                         const ON_2dVector delta = *pointer - candidate.anchor.at;
                                         const auto clip = inset_clip(reader.rows(), inset);
                                         const auto inside = [&](const ON_Curve& outline) {
                                             const ON_3dPoint sample{0.5 + delta.x / (2.0 * radius), 0.5 + delta.y / (2.0 * radius), 0.0};
                                             return RhinoPointInPlanarClosedCurve(sample, outline, ON_xy_plane, ON_ZERO_TOLERANCE) > 0;
                                         };
                                         return placed == transform && (clip ? inside(*clip) : delta.Length() <= radius) ? std::optional{Pick_sample{}} : std::nullopt;
                                     })
                               : point_hit(world, inset_anchor(reader, inset), placed);
            },
            [&](const rhino_image& image) { return pointer && device ? reached(image_box_of(reader, image, *device * placed)) : point_hit(world, place_of(reader, image.at), placed); },
            [&](const rhino_uuid& item) {
                return object_of(document_of(reader.evaluation()), item).and_then([&](const CRhinoObject& object) {
                    const auto sample = [](const CRhinoObjRef& reference) static -> std::optional<Pick_sample> {
                        ON_3dPoint point;
                        return Pick_sample{
                            .distance = reference.SelectionDistance(), .selection_depth = reference.SelectionDepth(), .point = reference.SelectionPoint(point) ? std::optional{point} : std::nullopt
                        };
                    };
                    return copy.local().and_then([&](const CRhinoPickContext& local) {
                        CRhinoObjRefArray hits;
                        return object.Pick(local, hits) > 0 ? nearest_of(hits, sample) : std::nullopt;
                    });
                });
            },
            [&](const rhino_path&) { return near() ? copy.local().and_then(path_hit) : std::nullopt; },
            [&](const values::One_of<rhino_sector, rhino_ruler, rhino_shape> auto&) { return near() ? copy.local().and_then(traced) : std::nullopt; }
        });
    };
    return region ? boxed(bounds_of(reader, primitive)).and_then([&](bool inside) { return inside ? std::optional{Pick_sample{}} : sampled(); }) : sampled();
}

auto enclosed(const Reader& reader, const CRhinoPickContext& context) -> std::vector<ON_COMPONENT_INDEX> {
    const Rows& rows = reader.rows();
    const auto components_in = [](const CRhinoPickContext& local, const ON_SubD& subd) {
        CRhinoSubDPickSettings settings = CRhinoSubDPickSettings::CreateFromObjectAndGetObjectFilters(subd, false, true, ON::meshcomponent_reference, 0U);
        settings.m_bReturnMultipleSubobjects = true;
        return subd_points(local, subd, settings)
            .transform([](const ON_SimpleArray<ON_SubDComponentPoint>& points) {
                return points | std::views::transform([](const ON_SubDComponentPoint& point) static { return point.m_component_ptr.ComponentIndex(); }) | std::ranges::to<std::vector>();
            })
            .value_or(std::vector<ON_COMPONENT_INDEX>{});
    };
    const auto within = [&](std::uint32_t copy) {
        Copy_pick picking{.world = context, .placed = reader.placement().frame.sized * copy_of(reader.placement(), copy)};
        return picking.local()
            .transform([&](const CRhinoPickContext& local) {
                return slice(rows.primitives, reader.row().primitives)
                       | std::views::transform(as<rhino_geometry_primitive>)
                       | std::views::join
                       | std::views::transform([&rows](const rhino_geometry_primitive& row) { return as<ON_SubD>(rows.geometries[row.geometry]); })
                       | std::views::join
                       | std::views::transform([&local, &components_in](const ON_SubD& subd) { return components_in(local, subd); })
                       | std::views::join
                       | std::ranges::to<std::vector>();
            })
            .value_or(std::vector<ON_COMPONENT_INDEX>{});
    };
    return (std::views::indices(reader.placement().copies) | std::views::transform(within) | std::views::join | std::ranges::to<std::flat_set<ON_COMPONENT_INDEX>>()).extract();
}

namespace {

// --- [LISTS]

auto clipped_context(CRhinoPickContext context) -> CRhinoPickContext {
    const auto updated = [&] {
        context.UpdateClippingPlanes();
        return std::move(context);
    };
    return context.m_bSetClippingPlanes ? updated() : std::move(context);
}

auto pick_point(List& list, Evaluation& evaluation, const CRhinoViewport& viewport, ON_2dPoint pointer, const Selection& selection, const CRhinoPickContext& original) -> std::optional<Hit> {
    const auto projection = [&](ON::coordinate_system system) -> std::optional<ON_Xform> {
        ON_Xform transform;
        return viewport.VP().GetXform(ON::world_cs, system, transform) ? std::optional{transform} : std::nullopt;
    };
    const auto device = projection(ON::screen_cs);
    const auto camera = projection(ON::camera_cs);
    ON_Line pick_line;
    const bool chord = viewport.VP().GetFrustumLine(pointer.x, pointer.y, pick_line);
    const auto model_hit = [&](const Reader& reader, const CRhinoPickContext& context, double pixels) {
        const Placement& placement = reader.placement();
        const bool passive = reader.row().input.kind == rhino_input_kind_passive;
        const auto near_copy = [&](std::uint32_t copy) -> std::optional<Hit> {
            const ON_Xform repeated = copy_of(placement, copy);
            Copy_pick picking{.world = context, .placed = placement.frame.sized * repeated};
            const auto sample = [&](std::uint32_t primitive) { return pick_sample(reader, primitive, picking, device, pointer, pixels); };
            const auto nearest = nearest_of(reader.rows().facts[reader.part()].primitives_on(copy), sample);
            return nearest.transform([&](const Pick_sample& picked) {
                const ON_3dPoint origin = placement.frame.xform * repeated * ON_3dPoint::Origin;
                return Hit{
                    .distance = picked.distance * pixels / evaluation.dpi,
                    .depth = camera ? -(*camera * origin).z : 0.0,
                    .selection_distance = picked.distance,
                    .selection_depth = picked.selection_depth,
                    .origin = origin,
                    .selection_point = picked.point ? picking.placed * *picked.point : origin,
                    .part = reader.part(),
                    .component = picked.component,
                    .background = picked.background,
                    .passive = passive
                };
            });
        };
        const auto read = [&] {
            return nearest_of(accepted(reader, 0U, Claim::readout), [&](const Candidate& candidate) -> std::optional<Hit> {
                const double distance = candidate.anchor.box.MinimumDistanceTo(ON_3dPoint{pointer});
                const ON_3dPoint origin = placement.frame.xform * ON_3dPoint::Origin;
                return distance <= pixels ? std::optional{Hit{
                                                .distance = distance / evaluation.dpi,
                                                .depth = camera ? -(*camera * origin).z : 0.0,
                                                .selection_distance = distance / pixels,
                                                .origin = origin,
                                                .selection_point = origin,
                                                .part = reader.part(),
                                                .passive = passive
                                            }}
                                          : std::nullopt;
            });
        };
        return nearer(nearest_of(std::views::indices(placement.copies), near_copy), read());
    };
    const auto context_within = [&](double pixels) {
        const std::array edges{std::floor(pointer.x - pixels), std::floor(pointer.y - pixels), std::ceil(pointer.x + pixels), std::ceil(pointer.y + pixels)};
        return (chord ? pixels_of(edges) : std::nullopt).and_then([&](const ON_4iRect& box) -> std::optional<CRhinoPickContext> {
            CRhinoPickContext context = original;
            context.m_pick_line = pick_line;
            ON_Xform clip;
            return viewport.GetPickXform(box, clip) && context.m_pick_region.SetObjectToClipTransformation(clip) ? std::optional{std::move(context)} : std::nullopt;
        });
    };
    const auto near_parts = [&](auto&& alike) {
        const double pixels = (*std::ranges::begin(alike)).pixels;
        const auto context = context_within(pixels);
        return nearest_of(alike, [&](const Reach& reach) { return context.and_then([&](const auto& held) { return model_hit(reach.reader, held, pixels); }); });
    };
    const auto reach_of = [&evaluation](const Reader& reader) { return Reach{.reader = reader, .pixels = std::max(style_of(reader, reader.row().style).pickbox_radius * evaluation.dpi, 1.0)}; };
    const auto valid = [](const Reach& reach) static { return ON_IsValidPositiveNumber(reach.pixels); };
    const auto alike = [](const Reach& left, const Reach& right) static { return identical(left.pixels, right.pixels); };
    return nearest_of(selected(list, evaluation, selection) | std::views::transform(reach_of) | std::views::filter(valid) | std::views::chunk_by(alike), near_parts);
}

auto pick_point(List& list, const CRhinoViewport& viewport, ON_2dPoint pointer, const Selection& selection, const CRhinoPickContext& original, std::optional<Clock::time_point> unseen = std::nullopt)
    -> std::optional<Hit> {
    return (pointer.IsValid() ? shown_in(list, viewport, unseen) : std::nullopt).and_then([&](Evaluation& evaluation) {
        return ON_IsValidPositiveNumber(evaluation.dpi) ? pick_point(list, evaluation, viewport, pointer, selection, original) : std::nullopt;
    });
}

// --- [BOUNDS]

auto part_bounds(const Reader& reader, std::optional<const CRhinoViewport&> viewport, Clock::time_point now) -> ON_BoundingBox {
    const Placement& placement = reader.placement();
    const Part_facts& facts = reader.rows().facts[reader.part()];
    return std::ranges::fold_left(indices_of(reader.row().primitives), ON_BoundingBox::EmptyBoundingBox, [&](const ON_BoundingBox& joined, std::uint32_t primitive) {
        const ON_BoundingBox local = bounds_of(reader, primitive);
        const auto lettered = [&](const Look& look) { return std::optional{look.font_size * reader.evaluation().dpi}; };
        const auto height =
            !viewport ? std::nullopt
                      : reader.rows().primitives[primitive].shape.visit(values::Overloaded{
                            [&](const rhino_ruler& ruler) { return lettered(look_with(reader, ruler.label_style, placement.state, now)); },
                            [&](const rhino_label&) { return lettered(look_with(reader, reader.row().style, placement.state, now)); },
                            [](const values::
                                    One_of<rhino_geometry_primitive, rhino_place, rhino_sector, rhino_path, rhino_shape, rhino_image, rhino_uuid, rhino_field, rhino_burst, rhino_inset> auto&) static {
                                return std::optional<double>{};
                            }
                        });
        auto drawn = std::views::indices(placement.copies) | std::views::filter([&](std::uint32_t copy) { return std::ranges::contains(facts.primitives_on(copy), primitive); });
        return std::ranges::fold_left(drawn, joined, [&](ON_BoundingBox box, std::uint32_t copy) {
            ON_BoundingBox placed = local;
            double pixels = 0.0;
            const auto reached = [&] {
                const double across = height && viewport->VP().GetWorldToScreenScale(placed.Center(), &pixels) && pixels > 0.0 ? *height / pixels : 0.0;
                const ON_3dVector reach{across, across, across};
                return united(box, ON_BoundingBox{placed.m_min - reach, placed.m_max + reach});
            };
            return placed.IsValid() && placed.Transform(placement.frame.sized * copy_of(placement, copy)) ? reached() : box;
        });
    });
}

auto list_bounds(List& list, Evaluation& evaluation, std::optional<const CRhinoViewport&> viewport, Clock::time_point now) -> ON_BoundingBox {
    const bool hidden = magic_enum::enum_flags_test(list.rows->presence, rhino_presence_flags_hidden);
    const auto measured = [&] {
        auto boxes = indices_of(list.rows->parts)
                     | std::views::filter([&](std::uint32_t index) { return evaluation.placements[index].shown > 0.0 && !list.marked[index].hidden; })
                     | std::views::transform([&](std::uint32_t part) { return part_bounds(Reader{list, evaluation, part}, viewport, now); });
        return std::ranges::fold_left(boxes, ON_BoundingBox::EmptyBoundingBox, united);
    };
    const bool held = !list.rows->referencing && evaluation.viewport == (viewport ? viewport->RuntimeSerialNumber() : 0U);
    return hidden ? ON_BoundingBox::EmptyBoundingBox : held && evaluation.bounds ? *evaluation.bounds : held ? evaluation.bounds.emplace(measured()) : measured();
}

}

// --- [PARTS]

auto shown_in(List& list, const CRhinoViewport& viewport, std::optional<Clock::time_point> unseen) -> std::optional<Evaluation&> {
    const auto held = list.evaluation(viewport.RuntimeSerialNumber());
    const auto renewed = [&](Clock::time_point at) {
        return values::borrowed(viewport.DisplayPipeline()).and_then(view_of).and_then([&](const View& view) -> std::optional<Evaluation&> { return prepare(list, view, at); });
    };
    const bool current = held && held->refreshed && held->refreshed->values.revision == list.revision;
    return current ? held : held.transform([](const Evaluation& evaluation) { return evaluation.at; }).or_else([&] { return unseen; }).and_then(renewed);
}

auto pick(List& list, const CRhinoViewport& viewport, ON_2dPoint pointer, const Selection& selection, Clock::time_point now) -> std::optional<Hit> {
    CRhinoPickContext context;
    context.m_view = viewport.ParentView();
    context.m_pick_mode = viewport.DisplayModeIsShaded() ? CRhinoPickContext::shaded_pick : CRhinoPickContext::wireframe_pick;
    context.UpdateClippingPlanes();
    return pick_point(list, viewport, pointer, selection, context, now);
}

auto pick(List& list, const CRhinoPickContext& context, const Selection& selection) -> std::optional<Hit> {
    return values::borrowed(context.m_view).and_then([&](const CRhinoView& view) {
        const CRhinoViewport& viewport = view.ActiveViewport();
        ON_Xform screen;
        return viewport.VP().GetXform(ON::world_cs, ON::screen_cs, screen) ? pick_point(list, viewport, ON_2dPoint{screen * context.m_pick_line.from}, selection, clipped_context(context))
                                                                           : std::nullopt;
    });
}

auto pick(const CRhinoObject& object, List& list, const CRhinoPickContext& context, const Selection& selection, CRhinoObjRefArray& picked, Clock::time_point now) -> int {
    const auto point = [&](const Hit& hit) {
        CRhinoObjRef reference{&object, context};
        reference.SetSelectionPoint(hit.selection_point);
        reference.SetSelectionDepth(hit.selection_depth);
        reference.SetSelectionDistance(hit.selection_distance);
        return reference;
    };
    const auto region = [&](ON_PickType type) -> std::optional<CRhinoObjRef> {
        const bool window = type == ON_PickType::WindowPick;
        const auto shown = values::borrowed(context.m_view).and_then([&](const CRhinoView& view) { return shown_in(list, view.ActiveViewport()); });
        Evaluation& evaluation = shown ? *shown : viewless(list, now);
        const CRhinoPickContext clipped = clipped_context(context);
        auto parts = selected(list, evaluation, selection);
        const auto matches = [window](auto&& range, auto test) { return window ? !std::ranges::empty(range) && std::ranges::all_of(range, test) : std::ranges::any_of(range, test); };
        const auto part_matches = [&](const Reader& reader) {
            const Placement& placement = reader.placement();
            const Part_facts& facts = reader.rows().facts[reader.part()];
            const auto copy_picked = [&](std::uint32_t copy) {
                Copy_pick picking{.world = clipped, .placed = placement.frame.sized * copy_of(placement, copy)};
                return matches(facts.primitives_on(copy), [&](std::uint32_t primitive) { return pick_sample(reader, primitive, picking, {}, {}, 1.0).has_value(); });
            };
            return matches(std::views::indices(placement.copies) | std::views::filter([&facts](std::uint32_t copy) { return !std::ranges::empty(facts.primitives_on(copy)); }), copy_picked);
        };
        const bool found = matches(parts, part_matches);
        return found ? std::optional{CRhinoObjRef{&object, context}} : std::nullopt;
    };
    const ON_PickType type = context.PickType();
    const auto hit = type == ON_PickType::PointPick ? pick(list, context, selection).transform(point) : type == ON_PickType::Unset ? std::nullopt : region(type);
    std::ranges::for_each(hit, [&](const CRhinoObjRef& reference) { picked.Append(reference); });
    return static_cast<int>(hit.has_value());
}

auto bounds_of(List& list, std::optional<const CRhinoViewport&> viewport, Clock::time_point now) -> ON_BoundingBox {
    const std::optional<const CRhinoDisplayPipeline&> pipeline = viewport.and_then([](const CRhinoViewport& held) { return values::borrowed<const CRhinoDisplayPipeline>(held.DisplayPipeline()); });
    return pipeline ? bounds_of(list, *pipeline, now) : list_bounds(list, viewless(list, now), viewport, now);
}

auto bounds_of(List& list, const CRhinoDisplayPipeline& pipeline, Clock::time_point now) -> ON_BoundingBox {
    const auto viewport = values::borrowed(pipeline.GetRhinoVP());
    const auto departed = [&](Departure& departure) {
        const auto held = std::ranges::find_if(departure.evaluations, [&viewport](const Evaluation& evaluation) { return viewport && evaluation.viewport == viewport->RuntimeSerialNumber(); });
        const auto measured = [&](Evaluation& evaluation) {
            return std::ranges::fold_left(departure.parts | std::views::transform([&](std::uint32_t part) { return part_bounds(Reader{departure.snapshot, evaluation, part}, viewport, now); }),
                ON_BoundingBox::EmptyBoundingBox,
                united);
        };
        return held == departure.evaluations.end() ? ON_BoundingBox::EmptyBoundingBox : held->bounds ? *held->bounds : held->bounds.emplace(measured(*held));
    };
    return std::ranges::fold_left(list.departures | std::views::transform(departed),
        prepare_frame(list, pipeline, now).transform([&](Evaluation& evaluation) { return list_bounds(list, evaluation, viewport, evaluation.frame->at); }).value_or(ON_BoundingBox::EmptyBoundingBox),
        united);
}

auto span_of(List& list, const CRhinoViewport& viewport, std::uint32_t part) -> std::optional<double> {
    return (part < list.rows->parts.size() ? shown_in(list, viewport) : std::nullopt).and_then([&](Evaluation& evaluation) -> std::optional<double> {
        const ON_BoundingBox box = screen_box_of(Reader{list, evaluation, part}, evaluation.screen);
        const double extent = box.IsValid() ? std::max(box.m_max.x - box.m_min.x, box.m_max.y - box.m_min.y) : 0.0;
        return extent > 0.0 ? std::optional{extent} : std::nullopt;
    });
}

}
