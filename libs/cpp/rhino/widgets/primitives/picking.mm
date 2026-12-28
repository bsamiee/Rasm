#include "picking.hpp"

#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <flat_set>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "insets.hpp"
#include "paints.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/identities.h"
#include "rhino/viewport/displays.hpp"
#include "rhino/viewport/passes.hpp"
#include "rhino/widgets/drawing/styles.hpp"
#include "rhino/widgets/drawing/views.hpp"
#include "rhino/widgets/lists/display_lists.h"
#include "rhino/widgets/lists/display_lists.hpp"
#include "rhino/widgets/lists/evaluations.hpp"
#include "rhino/widgets/lists/motions.hpp"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/text/labels.hpp"
#include "rhino/widgets/text/lettering.hpp"
#include "shapes.hpp"

using data::outcomes::borrowed;
using data::outcomes::One_of;
using data::outcomes::Overloaded;

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Pick_sample {
    double distance{};
    double selection_depth{};
    std::optional<ON_3dPoint> point{};
    std::optional<ON_2dPoint> surface{};
    std::optional<ON_2dPoint> source{};
    std::optional<ON_Xform> pictured{};
    ON_COMPONENT_INDEX component{};
    bool background{};

    auto rank() const noexcept { return std::tuple{background, distance, -selection_depth}; }
};

struct Pickbox {
    ON_2dPoint at;
    double radius;
    std::uint32_t copy;
    bool interiors{true};
};

struct Copy_pick {
    std::reference_wrapper<const CRhinoPickContext> world;
    ON_Xform placed;
    std::optional<std::optional<CRhinoPickContext>> moved{};

    auto local() -> std::optional<const CRhinoPickContext&>;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [HITS]

auto matches(std::ranges::forward_range auto&& elements, bool window, auto test) -> bool {
    return window ? !std::ranges::empty(elements) && std::ranges::all_of(elements, test) : std::ranges::any_of(elements, test);
}

auto pick_sequence(std::ranges::forward_range auto&& elements, const CRhinoPickContext& context, auto sample) -> std::optional<Pick_sample> {
    const auto enclosed = [&] {
        return matches(elements, context.m_pick_style == CRhinoPickContext::window_pick, [&](auto&& element) { return sample(element).has_value(); }) ? std::optional{Pick_sample{}} : std::nullopt;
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

template <auto Pick = &CRhinoPickContext::PickNurbsCurve>
auto curve_hit(const CRhinoPickContext& context, const auto& curve) -> std::optional<Pick_sample> {
    Pick_sample hit;
    double parameter = ON_UNSET_VALUE;
    const bool found = std::invoke(Pick, context, curve, &parameter, &hit.selection_depth, &hit.distance);
    const bool located = found && context.m_pick_style == CRhinoPickContext::point_pick && ON_IsValid(parameter);
    hit.point = located ? valid(curve.PointAt(parameter)) : std::nullopt;
    return found ? std::optional{hit} : std::nullopt;
}

auto point_hit(const CRhinoPickContext& context, const ON_3dPoint& point, const ON_Xform& placed = ON_Xform::IdentityTransformation) -> std::optional<Pick_sample> {
    Pick_sample hit{.point = point};
    return context.PickPoint(placed * point, &hit.selection_depth, &hit.distance) ? std::optional{hit} : std::nullopt;
}

auto screen_hit(const CRhinoPickContext& context, const ON_3dPoint& point, const ON_Xform& placed, double distance) -> std::optional<Pick_sample> {
    ON_3dPoint clip;
    constexpr unsigned int depth_planes = ON_ClippingRegion::near_plane_bitmask | ON_ClippingRegion::far_plane_bitmask | ON_ClippingRegion::clip_plane_bitmask | ON_ClippingRegion::negw_bitmask;
    return distance <= 1.0 && (context.m_pick_region.TransformPoint(placed * point, clip) & depth_planes) == 0U
               ? std::optional{Pick_sample{.distance = distance, .selection_depth = clip.z, .point = point}}
               : std::nullopt;
}

auto mesh_hit(const CRhinoPickContext& context, const ON_Mesh& mesh, bool shaded) -> std::optional<Pick_sample> {
    Pick_sample hit;
    ON_3dPoint point = ON_3dPoint::UnsetPoint;
    int kind = -1;
    int index = -1;
    const bool found = context.PickMesh(&mesh, shaded ? 1 : 0, &point, nullptr, nullptr, &hit.selection_depth, &hit.distance, &kind, &index);
    constexpr std::array components{ON_COMPONENT_INDEX::mesh_vertex, ON_COMPONENT_INDEX::meshtop_edge, ON_COMPONENT_INDEX::mesh_face};
    hit.component = index >= 0 && kind >= 0 && std::cmp_less(kind, components.size()) ? ON_COMPONENT_INDEX{components[static_cast<std::size_t>(kind)], index} : ON_COMPONENT_INDEX::UnsetComponentIndex;
    hit.point = valid(point);
    return found ? std::optional{hit} : std::nullopt;
}

auto fill_hit(const CRhinoPickContext& context, const ON_Hatch& hatch) -> std::optional<Pick_sample> {
    const ON_Plane& plane = hatch.Plane();
    const auto crossing = [&] {
        const ON_Xform local = context.m_pick_region.InverseObjectToClipTransformation();
        return ON_Line{local * ON_3dPoint{0.0, 0.0, 1.0}, local * ON_3dPoint{0.0, 0.0, -1.0}};
    };
    const auto hit = [&] { return crossing_of(context.m_pick_style == CRhinoPickContext::crossing_pick ? crossing() : context.m_pick_line, plane); };
    return (context.m_pick_style == CRhinoPickContext::window_pick ? std::nullopt : hit()).and_then([&](const ON_3dPoint& point) {
        ON_3dPoint local = ON_3dPoint::Origin;
        const auto covers = [&](int index) {
            const ON_HatchLoop* const loop = hatch.Loop(index);
            const ON_Curve* const curve = loop == nullptr ? nullptr : loop->Curve();
            return curve && RhinoPointInPlanarClosedCurve(local, *curve, ON_xy_plane, ON_ZERO_TOLERANCE) > 0 ? (loop->Type() == ON_HatchLoop::ltOuter ? 1 : -1) : 0;
        };
        const bool inside = plane.ClosestPointTo(point, &local.x, &local.y) && std::ranges::fold_left(std::views::indices(hatch.LoopCount()) | std::views::transform(covers), 0, std::plus{}) > 0;
        return inside ? point_hit(context, point) : std::nullopt;
    });
}

auto subd_points(const CRhinoPickContext& context, const ON_SubD& subd, const CRhinoSubDPickSettings& settings) -> std::optional<ON_SimpleArray<ON_SubDComponentPoint>> {
    ON_SimpleArray<ON_SubDComponentPoint> points;
    return context.PickSubD(ON_SubDMeshFragmentIterator{subd}, settings, points) > 0U ? std::optional{std::move(points)} : std::nullopt;
}

// --- [PRIMITIVES]

auto pick_geometry(const CRhinoPickContext& context, const Geometry& geometry) -> std::optional<Pick_sample> {
    Pick_sample hit;
    const auto picked = [&hit](bool held) { return held ? std::optional{hit} : std::nullopt; };
    const bool window = context.m_pick_style == CRhinoPickContext::window_pick;
    return geometry.visit(Overloaded{
        [&](const std::shared_ptr<const ON_PointCloud>& cloud) -> std::optional<Pick_sample> {
            int index = -1;
            const bool found = context.PickPointCloud(cloud->m_P.Count(), cloud->m_P.Array(), &index, &hit.selection_depth, &hit.distance);
            hit.point = index >= 0 && index < cloud->m_P.Count() ? std::optional{cloud->m_P[index]} : std::nullopt;
            hit.component = hit.point ? ON_COMPONENT_INDEX{ON_COMPONENT_INDEX::pointcloud_point, index} : ON_COMPONENT_INDEX::UnsetComponentIndex;
            return picked(found);
        },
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
            hit.point = valid(point);
            return picked(found);
        },
        [&](const std::shared_ptr<const ON_NurbsCage>& cage) {
            const std::array counts{cage->CVCount(0), cage->CVCount(1), cage->CVCount(2)};
            const auto vertices = std::views::indices(std::max(cage->CVCount() - 1, 0));
            return pick_sequence(vertices, context, [&](int vertex) {
                const std::array from{vertex / counts[2] / counts[1], (vertex / counts[2]) % counts[1], vertex % counts[2]};
                ON_3dPoint start;
                auto axes = std::views::indices(counts.size()) | std::views::filter([&](std::size_t axis) { return from[axis] + 1 < counts[axis]; });
                return cage->GetCV(from[0], from[1], from[2], start) && start.IsValid()
                           ? pick_sequence(axes,
                                 context,
                                 [&](std::size_t axis) {
                                     auto to = from;
                                     ++to[axis];
                                     ON_3dPoint end;
                                     return cage->GetCV(to[0], to[1], to[2], end) && end.IsValid() ? curve_hit<&CRhinoPickContext::PickLine>(context, ON_Line{start, end}) : std::nullopt;
                                 })
                           : std::nullopt;
            });
        },
        []<One_of<ON_Curve, ON_Hatch, ON_Brep, ON_Surface, ON_Mesh> Built>(const std::shared_ptr<const Built>&) static { return std::optional<Pick_sample>{}; }
    });
}

auto pick_form(const CRhinoPickContext& context, const Geometry& geometry, Primitive_cache& built, const Reader& reader, const Resolved_style& style, bool faces_only, bool interiors)
    -> std::optional<Pick_sample> {
    const auto mesh = as<ON_Mesh>(geometry);
    Solid& solid = *built.solid;
    const ON_Xform& model = context.m_bModelXformIsIdentity ? ON_Xform::IdentityTransformation : context.m_model_xform;
    const auto faces = [&] {
        return mesh ? mesh_hit(context, *mesh, true) : render_form(solid, built.filled, document_of(reader.evaluation().view)).and_then([&](const ON_Brep& form) {
            return pick_sequence(form.m_F, context, [&](const ON_BrepFace& face) {
                return borrowed(face.Mesh(ON::render_mesh)).and_then([&](const ON_Mesh& surface) { return mesh_hit(context, surface, true); }).transform([&](Pick_sample hit) {
                    hit.component = as<ON_Brep>(geometry) ? ON_COMPONENT_INDEX{ON_COMPONENT_INDEX::brep_face, face.m_face_index} : ON_COMPONENT_INDEX::UnsetComponentIndex;
                    return hit;
                });
            });
        });
    };
    const auto wires = [&] { return mesh ? mesh_hit(context, *mesh, false) : pick_sequence(solid.edges, context, [&](const ON_NurbsCurve& edge) { return curve_hit(context, edge); }); };
    const bool shaded = interiors && (faces_only || context.m_pick_mode == CRhinoPickContext::shaded_pick) && solid.material && shades(*solid.material, with_opacity(style.fill, style.opacity), model);
    const bool outlined = !faces_only && (mesh || !solid.edges.empty()) && style.width > 0.0 && painted(style.stroke, style.opacity);
    const auto interior = shaded ? faces() : std::nullopt;
    const auto exterior = outlined ? wires() : std::nullopt;
    return context.m_pick_style == CRhinoPickContext::window_pick && shaded && outlined ? (exterior ? interior : std::nullopt) : nearer(interior, exterior);
}

auto Copy_pick::local() -> std::optional<const CRhinoPickContext&> {
    const auto inverted = [&] {
        const std::optional<CRhinoPickContext>& held = moved ? *moved : moved.emplace(placed_context(world, placed));
        return held.transform(std::identity{});
    };
    return placed.IsIdentity() ? std::optional<const CRhinoPickContext&>{world.get()} : inverted();
}

auto box_hit(const CRhinoPickContext& context, ON_BoundingBox box, const ON_Xform& placed) -> std::optional<bool> {
    bool inside = false;
    return box.IsValid() && box.Transform(placed) && context.PickBox(box, &inside) ? std::optional{inside} : std::nullopt;
}

auto is_near(const Reader& reader, std::uint32_t primitive, const CRhinoPickContext& context, const ON_Xform& placed) -> bool {
    const Rows& rows = reader.rows();
    const auto boxed = [&] { return box_hit(context, reader.cache(primitive).bounds, placed).has_value(); };
    return rows.primitives[primitive].shape.visit(Overloaded{
        [&](const rhino_geometry_primitive& row) { return as<ON_Light>(rows.geometries[row.geometry]) || boxed(); },
        [&](const One_of<rhino_path, rhino_sector, rhino_ruler, rhino_shape> auto&) { return boxed(); },
        [&](const One_of<rhino_place, rhino_burst> auto&) { return point_hit(context, reader.cache(primitive).anchor, placed).has_value(); },
        [](const One_of<rhino_label, rhino_field, rhino_inset, rhino_image, rhino_uuid, rhino_picture> auto&) static { return true; }
    });
}

auto pick_sample(const Reader& reader, std::uint32_t primitive, Copy_pick& copy, const Resolved_style& style, std::optional<Pickbox> pointer = std::nullopt) -> std::optional<Pick_sample> {
    const CRhinoPickContext& world = copy.world;
    const ON_Xform& placed = copy.placed;
    Primitive_cache& built = reader.cache(primitive);
    const bool region = world.m_pick_style != CRhinoPickContext::point_pick;
    const bool interiors = !pointer || pointer->interiors;
    const auto traced = [&](const CRhinoPickContext& local, std::optional<const rhino_path&> path = {}) {
        const bool gradient_stroke = !interiors && !built.fill && ramp_of(built, style).has_value();
        const auto stroke_hit = [&](Stroke& stroke) {
            const auto sample = [&] {
                return stroke.nurbs ? curve_hit(local, *stroke.nurbs)
                                    : pick_sequence(stroke.lines(stroke.curve->Domain()), local, [&](const ON_Line& line) { return curve_hit<&CRhinoPickContext::PickLine>(local, line); });
            };
            const bool inked = painted(stroke.inked ? style.ink : style.stroke, style.opacity) || (!stroke.inked && gradient_stroke);
            return interiors || inked ? sample() : std::nullopt;
        };
        const auto outline = [&] { return pick_sequence(built.strokes, local, stroke_hit); };
        const auto filled = [&] {
            const bool covered = interiors && ((path && path->screen_rectangle) || fills(built, style));
            const bool background = interiors && !covered && path && !built.gradient && !visible(style.fill) && !visible(style.stroke);
            const auto interior = background || covered ? fill_hit(local, *built.fill) : std::nullopt;
            return background ? interior.transform([](Pick_sample hit) static {
                hit.background = true;
                return hit;
            })
                              : nearer(interior, outline());
        };
        return built.fill ? filled() : outline();
    };
    const auto reached = [&](const ON_BoundingBox& box) {
        return box.IsValid() ? screen_hit(world, built.anchor, placed, box.MinimumDistanceTo(ON_3dPoint{pointer->at}) / pointer->radius) : std::nullopt;
    };
    const auto sampled = [&] {
        return reader.rows().primitives[primitive].shape.visit(Overloaded{
            [&](const rhino_picture& picture) {
                const auto shows = [&](const ON_2dPoint& at) {
                    const ON_2dPoint from{picture.edge_from.x, picture.edge_from.y};
                    const ON_2dVector along = ON_2dPoint{picture.edge_to.x, picture.edge_to.y} - from;
                    const ON_2dVector off = at - from;
                    return ON_Interval{picture.crop_across.t0, picture.crop_across.t1}.Includes(at.x) && ON_Interval{picture.crop_down.t0, picture.crop_down.t1}.Includes(at.y)
                           && along.y * off.x >= along.x * off.y;
                };
                const auto sample = [&](const ON_Xform& source) {
                    return screen_point(source, ON_3dPoint{pointer->at}).and_then([&](const ON_2dPoint& at) -> std::optional<Pick_sample> {
                        const auto stands = [&] { return std::optional{sheet_of(picture) * ON_3dPoint{at}}; };
                        const auto point = picture.projection == rhino_picture_projection_screen ? std::nullopt : stands();
                        const auto cut = [&](const ON_PlaneEquation& plane) { return point && plane.ValueAt(placed * *point) > 0.0; };
                        const auto& frame = reader.evaluation().frame;
                        const bool sectioned = !lies_flat(picture) && frame && std::ranges::any_of(frame->sections, cut);
                        return shows(at) && !sectioned ? std::optional{Pick_sample{.point = point, .source = at, .pictured = source, .background = true}} : std::nullopt;
                    });
                };
                return pointer ? built.pictured.and_then(sample) : std::nullopt;
            },
            [&](const rhino_geometry_primitive& row) {
                const Geometry& geometry = reader.rows().geometries[row.geometry];
                const auto picked = [&](const CRhinoPickContext& local) {
                    const bool faces = row.display == rhino_geometry_display_faces;
                    const bool form = faces || (row.display == rhino_geometry_display_default && built.strokes.empty() && !built.fill);
                    return row.display == rhino_geometry_display_silhouette || (faces && !interiors) ? std::optional<Pick_sample>{}
                           : !form                                                                   ? traced(local)
                           : built.solid && (built.solid->form || as<ON_Mesh>(geometry))             ? pick_form(local, geometry, built, reader, style, faces, interiors)
                                                                                                     : pick_geometry(local, geometry);
                };
                return copy.local().and_then(picked);
            },
            [&](const One_of<rhino_place, rhino_burst> auto&) { return point_hit(world, built.anchor, placed); },
            [&](const rhino_label&) {
                return pointer.and_then([&](const Pickbox& location) { return reader.accepted(primitive, Claim::label, location.copy); }).and_then([&](const Candidate& candidate) {
                    return reached(candidate.anchor.box);
                });
            },
            [&](const rhino_field& field) {
                const auto corners = corners_of(field);
                const std::array triangles{std::array{corners[0], corners[1], corners[2]}, std::array{corners[0], corners[2], corners[3]}};
                return copy.local().and_then([&](const CRhinoPickContext& local) {
                    return pick_sequence(triangles, local, [&](const auto& triangle) {
                        ON_PickPoint hit;
                        const bool found = local.PickTriangle(triangle.data(), static_cast<const ON_4dPoint*>(nullptr), nullptr, hit);
                        return !found   ? std::nullopt
                               : region ? std::optional{Pick_sample{}}
                                        : std::optional{Pick_sample{.distance = hit.m_distance, .selection_depth = hit.m_depth, .point = hit.m_point}};
                    });
                });
            },
            [&](const rhino_inset& inset) {
                const auto within = [&](const Candidate& candidate) {
                    return lens_of(reader.rows(), inset, candidate).includes(pointer->at) ? screen_hit(world, built.anchor, placed, 0.0) : std::nullopt;
                };
                return pointer ? reader.accepted(primitive, Claim::inset, pointer->copy).and_then(within) : point_hit(world, built.anchor, placed);
            },
            [&](const rhino_image&) {
                const auto surface = [&] {
                    const auto& evaluation = reader.evaluation();
                    const ON_Xform model = world.m_bModelXformIsIdentity ? placed : world.m_model_xform * placed;
                    const ON_BoundingBox box = built.image_box(evaluation.view.device * model, evaluation.dpi);
                    return reached(box).transform([&](Pick_sample hit) {
                        hit.surface =
                            ON_2dPoint{ON_Interval{box.m_min.x, box.m_max.x}.NormalizedParameterAt(pointer->at.x), ON_Interval{box.m_min.y, box.m_max.y}.NormalizedParameterAt(pointer->at.y)};
                        return hit;
                    });
                };
                return pointer ? surface() : point_hit(world, built.anchor, placed);
            },
            [&](const rhino_uuid& item) {
                return object_of(document_of(reader.evaluation().view), item).and_then([&](const CRhinoObject& object) {
                    const auto sample = [](const CRhinoObjRef& reference) static -> std::optional<Pick_sample> {
                        ON_3dPoint point;
                        return Pick_sample{
                            .distance = reference.SelectionDistance(),
                            .selection_depth = reference.SelectionDepth(),
                            .point = reference.SelectionPoint(point) ? std::optional{point} : std::nullopt,
                            .component = reference.GeometryComponentIndex()
                        };
                    };
                    return copy.local().and_then([&](const CRhinoPickContext& local) {
                        CRhinoObjRefArray hits;
                        return object.Pick(local, hits) > 0 ? nearest_of(hits, sample) : std::nullopt;
                    });
                });
            },
            [&](const rhino_path& path) { return copy.local().and_then([&](const CRhinoPickContext& local) { return traced(local, path); }); },
            [&](const One_of<rhino_sector, rhino_ruler, rhino_shape> auto&) { return copy.local().and_then(traced); }
        });
    };
    return region ? box_hit(world, bounds_of(reader, primitive), placed).and_then([&](bool inside) { return inside ? std::optional{Pick_sample{}} : sampled(); }) : sampled();
}

}

auto enclosed(const Reader& reader, const CRhinoPickContext& context) -> std::vector<ON_COMPONENT_INDEX> {
    const Rows& rows = reader.rows();
    const std::uint32_t serial = reader.evaluation().view.serial;
    const auto viewport = serial != 0U ? viewport::viewport_of(serial) : borrowed(context.m_view).transform([](CRhinoView& view) static -> CRhinoViewport& { return view.ActiveViewport(); });
    const bool eligible = viewport || serial == 0U || !context.m_bSetClippingPlanes;
    CRhinoPickContext clipped = context;
    std::ranges::for_each(viewport, [&](const CRhinoViewport& port) { viewport::set_clipping(clipped, port); });
    const auto within = [&](std::uint32_t copy) {
        Copy_pick picking{.world = clipped, .placed = reader.placement().frame.placed(copy)};
        return picking.local()
            .transform([&](const CRhinoPickContext& local) {
                const auto subd_of = [&](std::uint32_t primitive) {
                    return as<rhino_geometry_primitive>(rows.primitives[primitive]).and_then([&](const rhino_geometry_primitive& row) { return as<ON_SubD>(rows.geometries[row.geometry]); });
                };
                const auto components = [&](const ON_SubD& subd) {
                    CRhinoSubDPickSettings settings = CRhinoSubDPickSettings::CreateFromObjectAndGetObjectFilters(subd, false, true, ON::meshcomponent_reference, 0U);
                    settings.m_bReturnMultipleSubobjects = true;
                    return subd_points(local, subd, settings);
                };
                return rows.facts[reader.part()].primitives_on(copy)
                       | std::views::transform(subd_of)
                       | std::views::join
                       | std::views::transform(components)
                       | std::views::join
                       | std::views::join
                       | std::views::transform([](const ON_SubDComponentPoint& point) static { return point.m_component_ptr.ComponentIndex(); })
                       | std::ranges::to<std::vector>();
            })
            .value_or(std::vector<ON_COMPONENT_INDEX>{});
    };
    return (std::views::indices(eligible ? reader.placement().copies : 0U) | std::views::transform(within) | std::views::join | std::ranges::to<std::flat_set<ON_COMPONENT_INDEX>>()).extract();
}

// --- [LISTS]

namespace {

auto without_planes(CRhinoPickContext context) -> CRhinoPickContext {
    context.m_bSetClippingPlanes = false;
    context.m_pick_region.m_clip_plane_count = 0;
    return context;
}

auto pick_point(const List& list, Evaluation& evaluation, const CRhinoViewport& viewport, const Selection& selection, CRhinoPickContext original, std::optional<ON_2dPoint> supplied = std::nullopt)
    -> std::optional<Hit> {
    const View& view = evaluation.view;
    const auto shown = list.shown(evaluation);
    const ON_Xform& model = original.m_bModelXformIsIdentity ? ON_Xform::IdentityTransformation : original.m_model_xform;
    const ON_Xform screen = view.device * model;
    const ON_2dPoint pointer = supplied.or_else([&] { return screen_point(screen, original.m_pick_line.from); }).value_or(ON_2dPoint::UnsetPoint);
    const auto [left, right] = std::minmax(view.port.left, view.port.right);
    const auto [top, bottom] = std::minmax(view.port.top, view.port.bottom);
    const bool inside = pointer.IsValid() && pointer.x >= left && pointer.x < right && pointer.y >= top && pointer.y < bottom;
    int near_depth = 0;
    int far_depth = 0;
    const bool projected = inside && view.viewport && view.viewport->GetScreenPort(nullptr, nullptr, nullptr, nullptr, &near_depth, &far_depth)
                           && (supplied ? view.viewport->GetFrustumLine(pointer.x, pointer.y, original.m_pick_line) : original.m_pick_line.IsValid());
    const auto pipeline = borrowed(projected ? viewport.DisplayPipeline() : nullptr);
    const ON_Xform depth_space = pipeline ? pipeline->ModelTransform().Inverse() * model : model;
    const bool live_depth = pipeline && evaluation.frame && !pipeline->RequiresCompleteDraw() && depth_space.IsValid();
    const bool in_front = pipeline && pipeline->DepthMode() == DM_ALWAYS_IN_FRONT;
    const auto model_hit = [&](const Reader& reader, const CRhinoPickContext& context, const CRhinoPickContext& above, double pixels) {
        const Placement& placement = reader.placement();
        const rhino_part& part = reader.row();
        const rhino_style& row = style_of(reader, part.style);
        const auto passes = passes_of(in_front, row);
        std::optional<Resolved_style> resolved;
        const auto style = [&] -> const Resolved_style& { return resolved ? *resolved : resolved.emplace(resolved_style_of(reader, evaluation.at)); };
        const bool front = std::ranges::contains(passes, viewport::Depth_test::Shown::always);
        const bool hidden = std::ranges::contains(passes, viewport::Depth_test::Shown::behind);
        const bool comparative = hidden && magic_enum::enum_flags_test(row.flags, rhino_style_flags_xray);
        const auto hit_on = [&](std::uint32_t copy, const ON_Xform& placed, const Pick_sample& picked) {
            const ON_3dPoint origin = placement.frame.origin_at(copy);
            const ON_3dPoint point = picked.point ? placed * *picked.point : origin;
            return Hit{
                .distance = picked.distance * pixels / evaluation.dpi,
                .depth = -(view.projection.camera * (model * point)).z,
                .selection_distance = picked.distance,
                .selection_depth = picked.selection_depth,
                .origin = origin,
                .selection_point = point,
                .surface = picked.surface,
                .part = reader.part(),
                .component = picked.component,
                .background = picked.background || menu_backdrop(part),
                .passive = part.input.kind == rhino_input_kind_passive,
                .priority = part.rank == 0U ? std::numeric_limits<std::uint32_t>::max() : part.rank,
                .identity = part.id,
                .source = picked.source,
                .contact_world = picked.source && picked.point ? std::optional{point} : std::nullopt,
                .pictured = picked.pictured
            };
        };
        const auto near_copy = [&](std::uint32_t copy) {
            const ON_Xform placed = placement.frame.placed(copy);
            Copy_pick tested{.world = front ? above : context, .placed = placed};
            Copy_pick foremost{.world = above, .placed = placed};
            return nearest_of(reader.rows().facts[reader.part()].primitives_on(copy), [&](std::uint32_t primitive) {
                const Primitive& shape = reader.rows().primitives[primitive];
                const bool label = is_shape<rhino_label>(shape);
                const auto sample = [&](bool interiors, const Resolved_style& ink) {
                    return pick_sample(reader, primitive, label ? foremost : tested, ink, Pickbox{.at = pointer, .radius = pixels, .copy = copy, .interiors = interiors})
                        .transform([&](const Pick_sample& picked) { return hit_on(copy, placed, picked); });
                };
                const auto reached = [&](Hit hit) -> std::optional<Hit> {
                    const bool revealed = hidden && !is_shape<rhino_field, rhino_burst, rhino_inset, rhino_picture>(shape);
                    const bool visible = front || label || !live_depth || (!comparative && revealed) || rhino::viewport::seen(*pipeline, depth_space * hit.selection_point);
                    return visible ? std::optional{hit} : comparative && revealed ? sample(false, fade(style(), row.occluded_opacity)) : std::nullopt;
                };
                return is_near(reader, primitive, tested.world, placed) ? sample(true, style()).and_then(reached) : std::nullopt;
            });
        };
        const auto read = [&] {
            return reader.accepted(0U, Claim::readout, 0U).and_then([&](const Candidate& candidate) {
                const double distance = candidate.anchor.box.MinimumDistanceTo(ON_3dPoint{pointer}) / pixels;
                return screen_hit(above, placement.frame.origin, ON_Xform::IdentityTransformation, distance).transform([&](const Pick_sample& hit) {
                    return hit_on(0U, ON_Xform::IdentityTransformation, hit);
                });
            });
        };
        return nearer(nearest_of(std::views::indices(placement.copies), near_copy), read());
    };
    const auto context_within = [&](double pixels) {
        CRhinoPickContext context = original;
        ON_Xform clip;
        const bool clipped = clip.ScreenToClip(pointer.x - pixels, pointer.x + pixels, pointer.y + pixels, pointer.y - pixels, near_depth, far_depth);
        return clipped && context.m_pick_region.SetObjectToClipTransformation(clip * screen) ? std::optional{std::move(context)} : std::nullopt;
    };
    const auto pixels_of = [&](const Reader& reader) { return std::max(style_of(reader, reader.row().style).pickbox_radius * evaluation.dpi, 1.0); };
    const auto alike = [&](const Reader& first, const Reader& second) { return identical(pixels_of(first), pixels_of(second)); };
    const auto near_parts = [&](auto group) {
        const double pixels = pixels_of(group.front());
        const auto context = ON_IsValidPositiveNumber(pixels) ? context_within(pixels) : std::nullopt;
        return context.and_then([&](const CRhinoPickContext& aperture) {
            const CRhinoPickContext above = without_planes(aperture);
            return nearest_of(group, [&](const Reader& reader) { return model_hit(reader, aperture, above, pixels); });
        });
    };
    const auto sampled = [&] {
        viewport::set_clipping(original, viewport);
        return nearest_of(selected(*shown, evaluation, selection) | std::views::chunk_by(alike), near_parts);
    };
    return projected ? sampled() : std::nullopt;
}

auto pick_point(List& list, const CRhinoPickContext& context, const Selection& selection, Clock::time_point now) -> std::optional<Hit> {
    return borrowed(context.PickType() == ON_PickType::PointPick ? context.m_view : nullptr).and_then([&](const CRhinoView& view) {
        const CRhinoViewport& viewport = view.ActiveViewport();
        return shown_in(list, viewport, now).and_then([&](Evaluation& evaluation) { return pick_point(list, evaluation, viewport, selection, context); });
    });
}

}

auto pick(List& list, const CRhinoViewport& viewport, ON_2dPoint pointer, const Selection& selection, Clock::time_point now, View_source source) -> std::optional<Hit> {
    return list.read(now, [&] {
        return shown_in(list, viewport, now, source).and_then([&](Evaluation& evaluation) {
            CRhinoPickContext context;
            context.m_view = viewport.ParentView();
            context.m_pick_mode = viewport.DisplayModeIsShaded() ? CRhinoPickContext::shaded_pick : CRhinoPickContext::wireframe_pick;
            return pick_point(list, evaluation, viewport, selection, context, pointer);
        });
    });
}

auto pick(List& list, const CRhinoPickContext& context, const Selection& selection, Clock::time_point now) -> std::optional<Hit> {
    return list.read(now, [&] { return pick_point(list, context, selection, now); });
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
        CRhinoPickContext clipped = context;
        const auto shown = borrowed(context.m_view).and_then([&](const CRhinoView& view) {
            const CRhinoViewport& port = view.ActiveViewport();
            viewport::set_clipping(clipped, port);
            return shown_in(list, port, now);
        });
        const auto current = shown.or_else([&] -> std::optional<Evaluation&> { return context.m_view != nullptr ? std::nullopt : std::optional<Evaluation&>{viewless(list, now)}; });
        return current.and_then([&](Evaluation& evaluation) {
            const auto snapshot = list.shown(evaluation);
            const auto part_matches = [&](const Reader& reader) {
                const Placement& placement = reader.placement();
                const Part_facts& facts = reader.rows().facts[reader.part()];
                const Resolved_style style = resolved_style_of(reader, evaluation.at);
                const auto copy_picked = [&](std::uint32_t copy) {
                    Copy_pick picking{.world = clipped, .placed = placement.frame.placed(copy)};
                    return matches(facts.primitives_on(copy), window, [&](std::uint32_t primitive) { return pick_sample(reader, primitive, picking, style).has_value(); });
                };
                return matches(
                    std::views::indices(placement.copies) | std::views::filter([&facts](std::uint32_t copy) { return !std::ranges::empty(facts.primitives_on(copy)); }), window, copy_picked);
            };
            return matches(selected(*snapshot, evaluation, selection), window, part_matches) ? std::optional{CRhinoObjRef{&object, context}} : std::nullopt;
        });
    };
    const auto hit = list.read(now, [&] {
        const ON_PickType type = context.PickType();
        return type == ON_PickType::PointPick ? pick_point(list, context, selection, now).transform(point) : type == ON_PickType::Unset ? std::nullopt : region(type);
    });
    std::ranges::for_each(hit, [&](const CRhinoObjRef& reference) { picked.Append(reference); });
    return static_cast<int>(hit.has_value());
}

namespace {

auto snap_all(std::ranges::input_range auto&& items, auto submit) -> bool {
    return std::ranges::fold_left(items, false, [&](bool changed, const auto& item) { return submit(item) || changed; });
}

auto bezier_spans(const ON_NurbsCurve& curve) { return std::views::indices(std::max(curve.CVCount() - curve.Degree(), 0)); }

auto measure_snap(const CRhinoSnapContext& context, CRhinoSnapEvent& event) -> void {
    const auto metrics = [&](const ON_3dPoint& at) {
        std::pair<double, double> result{};
        context.GetSnapDepth(at, &result.first, &result.second);
        return result;
    };
    const auto snapped = metrics(event.m_snap___point);
    std::tie(event.m_snap_depth, event.m_snap_distance) = snapped;
    std::tie(event.m_near_depth, event.m_near_distance) = event.m_near_point == event.m_snap___point ? snapped : metrics(event.m_near_point);
}

auto snap_event_at(const CRhinoObject& object, const CRhinoSnapContext& context, const ON_3dPoint& point, CRhinoAppSettings::osnap_mode mode, const ON_3dPoint& near) -> CRhinoSnapEvent {
    CRhinoSnapEvent found;
    found.m_objref = CRhinoObjRef{&object};
    found.m_snap_mode = mode;
    found.m_near_point = near;
    found.m_snap___point = point;
    measure_snap(context, found);
    return found;
}

auto add_intersections(const CRhinoObject& object, const ON_NurbsCurve& curve, const CRhinoSnapContext& local, const CRhinoSnapContext& source, const ON_Xform& placed) -> void {
    const bool intersecting = source.m_bIntSnapCheck && (local.m_snap_mode & CRhinoAppSettings::os_intersection) != 0U;
    const int capacity = intersecting ? RhMaxIntSnapCandidateCount() : 0;
    const auto candidate_of = [&](int span) {
        ON_BezierCurve bezier;
        double parameter = 0.0;
        const auto near = [&] {
            const ON_3dPoint point = bezier.PointAt(parameter);
            const ON_3dPoint world = local.m_object_to_world * point;
            CRhinoIntSnapCandidate candidate;
            candidate.m_bez = bezier;
            candidate.m_b2w = local.m_object_to_world;
            candidate.m_near_snap_xform = local.m_near_snap_xform;
            const ON_3dPoint at = placed * point;
            candidate.m_event = snap_event_at(object, source, at, CRhinoAppSettings::os_near, at);
            candidate.m_event.m_near_point = candidate.m_event.m_snap___point = world;
            candidate.m_event.m_objref.SetSelectionPoint(world);
            candidate.m_event.m_near_t = parameter;
            candidate.m_event.m_snap_t = parameter;
            candidate.m_tanline = ON_Line{world, world + candidate.m_b2w * bezier.TangentAt(parameter)};
            candidate.m_bCheckVisibility = local.m_bCheckVisibility;
            return candidate;
        };
        const bool snapped = source.m_int_snap_candidates.Count() < capacity && curve.ConvertSpanToBezier(span, bezier) && local.SnapToBBox(bezier.BoundingBox())
                             && local.NearSnapToBezier(bezier, &parameter, local.m_bCheckVisibility);
        return snapped ? std::optional{near()} : std::nullopt;
    };
    const auto append = [&](const CRhinoIntSnapCandidate& candidate) { const_cast<ON_ClassArray<CRhinoIntSnapCandidate>&>(source.m_int_snap_candidates).Append(candidate); };
    std::ranges::for_each(bezier_spans(curve), [&](int span) { std::ranges::for_each(candidate_of(span), append); });
}

auto snap_primitive(
    const Reader& reader, std::uint32_t primitive, const CRhinoObject& object, const CRhinoSnapContext& local, const CRhinoSnapContext& source, const ON_Xform& placed, CRhinoSnapEvent& event)
    -> bool {
    const Primitive_cache& built = reader.cache(primitive);
    const auto traced = [&](const ON_NurbsCurve& curve) {
        add_intersections(object, curve, local, source, placed);
        return RhinoSnapToNurbsCurve(&object, curve, local, event);
    };
    const bool strokes = snap_all(built.strokes, [&](const Stroke& stroke) { return stroke.nurbs && local.SnapToBBox(stroke.bounds) && traced(*stroke.nurbs); });
    const bool edges = built.solid && snap_all(built.solid->edges, [&](const ON_NurbsCurve& curve) { return local.SnapToBBox(curve.BoundingBox()) && traced(curve); });
    const bool marks = reader.rows().primitives[primitive].shape.visit(Overloaded{
        [&](const rhino_place&) {
            const ON_3dPoint& at = built.anchor;
            return (local.m_snap_mode & CRhinoAppSettings::os_point) != 0U && local.SnapToPoint(at, local.m_bCheckVisibility)
                   && event.CompareAndUpdate(snap_event_at(object, local, at, CRhinoAppSettings::os_point, at));
        },
        [&](const rhino_shape& shape) {
            CRhinoSnapEvent candidate;
            candidate.m_objref = CRhinoObjRef{&object};
            return RhCheckObjectSnapPoints(snaps_of(shape), local, candidate, std::bit_cast<ON_Xform>(shape.unit)) && event.CompareAndUpdate(candidate);
        },
        [](const One_of<rhino_geometry_primitive, rhino_sector, rhino_path, rhino_ruler, rhino_label, rhino_image, rhino_uuid, rhino_field, rhino_burst, rhino_inset, rhino_picture> auto&) static {
            return false;
        }
    });
    return marks || strokes || edges;
}

auto snap_copy(const Reader& reader, const CRhinoObject& object, const CRhinoSnapContext& base, const CRhinoSnapContext& source, CRhinoSnapEvent& event, std::uint32_t copy) -> bool {
    const ON_Xform placed = reader.placement().frame.placed(copy);
    const auto checked = [&](const CRhinoSnapContext& local) {
        CRhinoSnapEvent candidate;
        const bool hit = snap_all(reader.rows().facts[reader.part()].primitives_on(copy),
            [&](std::uint32_t primitive) { return local.SnapToBBox(bounds_of(reader, primitive)) && snap_primitive(reader, primitive, object, local, source, placed, candidate); });
        const auto updated = [&] {
            candidate.m_near_point = placed * candidate.m_near_point;
            candidate.m_snap___point = placed * candidate.m_snap___point;
            measure_snap(base, candidate);
            auto& owner = candidate.m_objref.Object() == nullptr ? (candidate.m_objref = CRhinoObjRef{&object}) : candidate.m_objref;
            owner.SetSelectionPoint(candidate.m_snap___point);
            return event.CompareAndUpdate(candidate, placed.IsIdentity() ? nullptr : &placed);
        };
        return hit && updated();
    };
    const auto transformed = [&] {
        CRhinoSnapContext local = base;
        ON_Xform inverse = placed;
        return placed.IsValid() && inverse.Invert() && local.TransformSnapContext(placed, inverse) && checked(local);
    };
    return placed.IsIdentity() ? checked(base) : transformed();
}

static_assert(std::cmp_equal(std::to_underlying(rhino_snap_curve_extent_segment), std::to_underlying(CRhinoInferredCurve::csSegment))
              && std::cmp_equal(std::to_underlying(rhino_snap_curve_extent_infinite), std::to_underlying(CRhinoInferredCurve::csInfinite))
              && std::cmp_equal(std::to_underlying(rhino_snap_curve_extent_ray), std::to_underlying(CRhinoInferredCurve::csRay)));

auto snap_curve(const Reader& reader, const rhino_snap_curve& row, const CRhinoObject& object, const CRhinoViewport& viewport, const CRhinoSnapContext& context, CRhinoSnapEvent& event) -> bool {
    const auto inference = std::to_underlying(row.inference);
    const bool inferring = row.inference != rhino_inference_flags_none;
    const auto enabled = [&row](rhino_snap_curve_flags flag) { return magic_enum::enum_flags_test(row.flags, flag); };
    const auto submit = [&](CRhinoSnapEvent& hit, const auto& parameter) {
        hit.m_objref.SetSelectionPoint(hit.m_snap___point);
        hit.m_bInferred = hit.m_bInferred || inferring;
        hit.m_type = static_cast<int>(static_cast<unsigned int>(hit.m_type) | inference);
        hit.m_snap_t = parameter(hit.m_snap_t);
        hit.m_near_t = parameter(hit.m_near_t);
        return event.CompareAndUpdate(hit);
    };
    const auto direct = [&](const ON_BezierCurve& guide, const auto& to_track) {
        double closest = 0.0;
        const bool near = context.NearSnapToBezier(guide, &closest, context.m_bCheckVisibility);
        const double seed = near ? closest : ON_Interval::ZeroToOne.Mid();
        const auto found = [&](CRhinoAppSettings::osnap_mode mode, double parameter) {
            const double near_t = near ? closest : parameter;
            CRhinoSnapEvent hit = snap_event_at(object, context, guide.PointAt(parameter), mode, guide.PointAt(near_t));
            hit.m_snap_t = parameter;
            hit.m_near_t = near_t;
            return submit(hit, to_track);
        };
        const auto locate = [&](rhino_snap_curve_flags flag, CRhinoAppSettings::osnap_mode mode, auto solve, const auto& reference) {
            double parameter = 0.0;
            return enabled(flag) && std::invoke(solve, context, guide, reference, seed, &parameter) && context.SnapToPoint(guide.PointAt(parameter), context.m_bCheckVisibility)
                   && found(mode, parameter);
        };
        const std::array updated{
            enabled(rhino_snap_curve_flags_near) && near && found(CRhinoAppSettings::os_near, closest),
            locate(rhino_snap_curve_flags_tangent, CRhinoAppSettings::os_tangent, &CRhinoSnapContext::TanSnapToBezier, context.m_basepoint),
            locate(rhino_snap_curve_flags_perpendicular, CRhinoAppSettings::os_perpendicular, &CRhinoSnapContext::PerpSnapToBezier, context.m_basepoint),
            locate(rhino_snap_curve_flags_quadrant, CRhinoAppSettings::os_quadrant, &CRhinoSnapContext::QuadSnapToBezier, context.m_cplane)
        };
        return std::ranges::contains(updated, true);
    };
    const auto inferred = [&](CRhinoInferredCurve& guide, CRhinoInferredCurve::eCurveStyle style, const auto& to_track, bool first, bool last) {
        const bool backward = first && !last && style == CRhinoInferredCurve::csInfinite && guide.Reverse();
        guide.m_style = first && last ? style : backward || (last && style != CRhinoInferredCurve::csSegment) ? CRhinoInferredCurve::csRay : CRhinoInferredCurve::csSegment;
        guide.m_type = static_cast<int>(inference);
        guide.m_bActive = enabled(rhino_snap_curve_flags_drawn) && context.m_view != nullptr && &context.m_view->ActiveViewport() == &viewport;
        CRhinoSnapEvent hit;
        hit.m_snap_mode = guide.SnapTo(context, hit);
        hit.m_objref = CRhinoObjRef{&object};
        return hit.m_snap_mode != CRhinoAppSettings::os_none && (inferring || hit.m_snap_mode == CRhinoAppSettings::os_near)
               && submit(hit, [&](double parameter) { return to_track(parameter, backward); });
    };
    const auto snap_track = [&](const Track& track) {
        ON_NurbsCurve curve;
        const int form = track.curve->GetNurbForm(curve);
        const auto style = track.closed ? CRhinoInferredCurve::csSegment : static_cast<CRhinoInferredCurve::eCurveStyle>(row.extent);
        const auto snapped = [&](int span) {
            CRhinoInferredCurve guide;
            const int knot = span + curve.Degree();
            const ON_Interval domain{curve.Knot(knot - 1), curve.Knot(knot)};
            const auto to_track = [&](double parameter, bool backward = false) {
                const double mapped = ON_IsValid(parameter) ? domain.ParameterAt(backward ? 1.0 - parameter : parameter) : ON_UNSET_VALUE;
                double source = mapped;
                return form == 1 || (ON_IsValid(mapped) && track.curve->GetCurveParameterFromNurbFormParameter(mapped, &source)) ? source : ON_UNSET_VALUE;
            };
            const bool converted = curve.ConvertSpanToBezier(span, guide);
            const bool hit = converted && direct(guide, to_track);
            const bool first = identical(domain.Min(), curve.Domain().Min());
            const bool last = identical(domain.Max(), curve.Domain().Max());
            const bool extends = enabled(rhino_snap_curve_flags_near) && ((first && style == CRhinoInferredCurve::csInfinite) || (last && style != CRhinoInferredCurve::csSegment));
            const bool guided = converted && (inferring || extends) && inferred(guide, style, to_track, first, last);
            return hit || guided;
        };
        return form != 0 && curve.ChangeDimension(3) && curve.Transform(reader.placement().frame.sized) && snap_all(bezier_spans(curve), snapped);
    };
    return track_of(reader, row.rail).transform(snap_track).value_or(false);
}

}

auto snap(List& list, const CRhinoObject& object, const CRhinoSnapContext& context, CRhinoSnapEvent& event, const Selection& selection, Clock::time_point now) -> bool {
    const auto document = object.DocumentRuntimeSerialNumber();
    const auto requested = [&] {
        const auto owner = context.m_view == nullptr ? document : context.m_view->DocumentRuntimeSerialNumber();
        const auto found = viewport::resolve_viewport(owner, std::bit_cast<rhino_uuid>(context.m_snap_viewport_id));
        return found ? std::optional<const CRhinoViewport&>{found->get()} : std::nullopt;
    };
    const auto viewport = ON_UuidIsNil(context.m_snap_viewport_id) ? borrowed<const CRhinoViewport>(context.m_view == nullptr ? nullptr : &context.m_view->ActiveViewport()) : requested();
    return &object != context.m_do_not_snap_to_me && list.read(now, [&] {
        return viewport
            .and_then([&](const CRhinoViewport& port) {
                const bool in_document = document == 0U || document == port.DocumentRuntimeSerialNumber();
                return (in_document ? shown_in(list, port, now) : std::nullopt).transform([&](Evaluation& evaluation) {
                    const_cast<CRhinoSnapContext&>(context).UpdateClippingPlanes(&port);
                    CRhinoSnapContext base = context;
                    base.m_int_snap_candidates.Empty();
                    base.m_snap_viewport_id = port.ViewportId();
                    const auto snapshot = list.shown(evaluation);
                    const bool parts = snap_all(selected(*snapshot, evaluation, selection), [&](const Reader& reader) {
                        return snap_all(std::views::indices(reader.placement().copies), [&](std::uint32_t copy) { return snap_copy(reader, object, base, context, event, copy); });
                    });
                    const auto held = snapshot->interaction.held();
                    const Rows& rows = *snapshot->rows;
                    const bool curves = snap_all(drag_slice(rows, held, rows.snap_curves, &rhino_drag::snap_curves),
                        [&](const rhino_snap_curve& row) { return snap_curve(Reader{*snapshot, evaluation, *held}, row, object, port, context, event); });
                    return parts || curves;
                });
            })
            .value_or(false);
    });
}

}
