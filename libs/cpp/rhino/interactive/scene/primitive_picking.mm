#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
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

auto nearer(std::optional<double> nearest, std::optional<double> hit) noexcept -> std::optional<double> { return !hit ? nearest : !nearest ? hit : std::optional{std::min(*nearest, *hit)}; }

template <std::ranges::input_range Elements, std::invocable<std::ranges::range_reference_t<Elements>> Hit>
auto nearest_of(Elements&& elements, Hit hit) -> std::optional<double> {
    return std::ranges::fold_left(
        std::forward<Elements>(elements), std::optional<double>{}, [&hit](std::optional<double> nearest, const auto& element) { return nearer(nearest, std::invoke(hit, element)); });
}

auto curve_hit(const CRhinoPickContext& context, const ON_Curve& curve) -> std::optional<double> {
    ON_NurbsCurve nurbs;
    double parameter = 0.0;
    double depth = 0.0;
    double distance = 0.0;
    return curve.GetNurbForm(nurbs) != 0 && context.PickNurbsCurve(nurbs, &parameter, &depth, &distance) ? std::optional{distance} : std::nullopt;
}

auto point_hit(const CRhinoPickContext& context, const ON_3dPoint& point) -> std::optional<double> {
    double depth = 0.0;
    double distance = 0.0;
    return context.PickPoint(point, &depth, &distance) ? std::optional{distance} : std::nullopt;
}

auto pick_context_of(const CRhinoViewport& viewport, ON_2dPoint pointer, double radius, const ON_Xform& sized) -> std::optional<CRhinoPickContext> {
    const auto pixel = [](double coordinate) { return static_cast<int>(std::lround(coordinate)); };
    CRhinoPickContext context;
    ON_Xform pick;
    if (!viewport.GetPickXform(ON_4iRect{pixel(pointer.x - radius), pixel(pointer.y - radius), pixel(pointer.x + radius), pixel(pointer.y + radius)}, pick)
        || !context.m_pick_region.SetObjectToClipTransformation(pick * sized) || !viewport.VP().GetFrustumLine(pointer.x, pointer.y, context.m_pick_line)) {
        return std::nullopt;
    }
    context.m_view = viewport.ParentView();
    context.m_bSetClippingPlanes = false;
    context.m_pick_line.Transform(sized.Inverse());
    context.m_model_xform = sized;
    context.m_bModelXformIsIdentity = sized.IsIdentity();
    context.m_model_xform_det = sized.Determinant();
    return context;
}

auto inside_fill(const CRhinoPickContext& context, const Primitive_cache& built) -> bool {
    double along = 0.0;
    if (!built.fill || built.strokes.empty() || !ON_Intersect(context.m_pick_line, built.fill->Plane(), &along)) {
        return false;
    }
    const ON_3dPoint point = context.m_pick_line.PointAt(along);
    const auto inside = [&](const Stroke& stroke) { return RhinoPointInPlanarClosedCurve(point, *stroke.curve, built.fill->Plane(), ON_ZERO_TOLERANCE) == 1; };
    return inside(built.strokes.front()) && std::ranges::none_of(built.strokes | std::views::drop(1), inside);
}

auto pick_geometry(const CRhinoPickContext& context, const Geometry& geometry, const Primitive_cache& built) -> std::optional<double> {
    double depth = 0.0;
    double distance = 0.0;
    const auto hit = [&distance](bool picked) { return picked ? std::optional{distance} : std::nullopt; };
    if (built.form) {
        return nearest_of(built.form->m_E, [&context](const ON_BrepEdge& edge) { return curve_hit(context, edge); });
    }
    return geometry.visit(Overloaded{
        [&](const std::shared_ptr<const ON_PointCloud>& cloud) {
            int index = 0;
            return hit(context.PickPointCloud(cloud->m_P.Count(), cloud->m_P.Array(), &index, &depth, &distance));
        },
        [&](const std::shared_ptr<const ON_Mesh>& mesh) { return hit(context.PickMesh(mesh.get(), 1, nullptr, nullptr, nullptr, &depth, &distance, nullptr, nullptr)); },
        [&](const std::shared_ptr<const ON_SubD>& subd) {
            ON_SimpleArray<ON_SubDComponentPoint> points;
            context.PickSubD(ON_SubDMeshFragmentIterator{*subd}, CRhinoSubDPickSettings::Defaults, points);
            return nearest_of(points, [](const ON_SubDComponentPoint& point) { return std::optional{point.m_pick_point.m_distance}; });
        },
        [&](const std::shared_ptr<const ON_Annotation>& annotation) { return hit(context.PickBox(annotation->BoundingBox())); },
        [&](const std::shared_ptr<const ON_TextDot>& dot) { return point_hit(context, dot->CenterPoint()); },
        [&](const std::shared_ptr<const ON_Light>& light) {
            ON_3dPoint point;
            return hit(context.PickLight(*light, point, &depth, &distance));
        },
        [&](const std::shared_ptr<const ON_NurbsCage>& cage) {
            const std::array<int, 3> counts{cage->CVCount(0), cage->CVCount(1), cage->CVCount(2)};
            const auto vertex = [&cage](const std::array<int, 3>& index) {
                ON_3dPoint point;
                return cage->GetCV(index[0], index[1], index[2], point) ? point : ON_3dPoint::UnsetPoint;
            };
            return nearest_of(std::views::iota(0, cage->CVCount() * 3), [&](int edge) {
                const int at = edge / 3;
                const auto axis = static_cast<std::size_t>(edge % 3);
                const std::array<int, 3> from{at / (counts[1] * counts[2]), (at / counts[2]) % counts[1], at % counts[2]};
                std::array<int, 3> to = from;
                to[axis] += 1;
                double parameter = 0.0;
                return hit(to[axis] < counts[axis] && context.PickLine(ON_Line{vertex(from), vertex(to)}, &parameter, &depth, &distance));
            });
        },
        [](const auto&) { return std::optional<double>{}; },
    });
}

// --- [SNAPPING]

auto snap_point(const CRhinoObject& object, const CRhinoSnapContext& context, const ON_3dPoint& point, CRhinoSnapEvent& event) -> bool {
    if ((context.m_snap_mode & CRhinoAppSettings::os_point) == 0U || !context.SnapToPoint(point)) {
        return false;
    }
    CRhinoSnapEvent found;
    found.m_objref = CRhinoObjRef{&object};
    found.m_snap_mode = CRhinoAppSettings::os_point;
    found.m_near_point = point;
    found.m_snap___point = point;
    context.GetSnapDepth(point, &found.m_snap_depth, &found.m_snap_distance);
    found.m_near_depth = found.m_snap_depth;
    found.m_near_distance = found.m_snap_distance;
    return event.CompareAndUpdate(found);
}

auto snap_curve(const CRhinoObject& object, const CRhinoSnapContext& context, const ON_Curve& curve, const ON_Xform& placed, CRhinoSnapEvent& event) -> bool {
    ON_NurbsCurve nurbs;
    return curve.GetNurbForm(nurbs) != 0 && nurbs.Transform(placed) && RhinoSnapToNurbsCurve(&object, nurbs, context, event);
}

}

// --- [PRIMITIVES]

auto bounds_of(const Reader& reader, std::uint32_t primitive) -> ON_BoundingBox {
    const Primitive_cache& built = reader.cache(primitive);
    const auto drawn = [&built](ON_BoundingBox box) {
        std::ranges::for_each(built.fill, [&box](const ON_Hatch& hatch) { hatch.GetBoundingBox(box, true); });
        std::ranges::for_each(built.strokes, [&box](const Stroke& stroke) { stroke.curve->GetBoundingBox(box, true); });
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

auto distance_of(const Reader& reader, std::uint32_t primitive, const CRhinoViewport& viewport, ON_2dPoint pointer, const ON_Xform& placed) -> std::optional<double> {
    const Primitive_cache& built = reader.cache(primitive);
    const double dpi = reader.evaluation().dpi;
    const double pickbox_radius = style_of(reader, reader.row().style).pickbox_radius;
    const std::optional<CRhinoPickContext> context = pick_context_of(viewport, pointer, pickbox_radius * dpi, placed);
    const auto picked = [&](auto pick) { return context.and_then(pick).transform([pickbox_radius](double normalized) { return normalized * pickbox_radius; }); };
    const auto traced = [&built](const CRhinoPickContext& held) {
        return inside_fill(held, built) ? std::optional{0.0} : nearest_of(built.strokes, [&held](const Stroke& stroke) { return curve_hit(held, *stroke.curve); });
    };
    const auto reached = [&](const ON_BoundingBox& box) {
        const double distance = box.MinimumDistanceTo(ON_3dPoint{pointer}) / dpi;
        return distance <= pickbox_radius ? std::optional{distance} : std::nullopt;
    };
    return reader.rows().primitives[primitive].shape.visit(Overloaded{
        [&](const rasm_rhino_geometry_primitive& geometry) {
            return picked([&](const CRhinoPickContext& held) { return nearer(traced(held), pick_geometry(held, reader.rows().geometries[geometry.geometry], built)); });
        },
        [&](const rasm_rhino_place& point) { return picked([&](const CRhinoPickContext& held) { return point_hit(held, place_of(reader, point)); }); },
        [&](const rasm_rhino_label&) { return nearest_of(accepted_labels(reader, primitive), [&reached](const Candidate& candidate) { return reached(candidate.anchor.box); }); },
        [&](const rasm_rhino_image& image) -> std::optional<double> {
            ON_Xform screen;
            if (!viewport.VP().GetXform(ON::world_cs, ON::screen_cs, screen)) {
                return std::nullopt;
            }
            return reached(image_box_of(reader, image, screen * placed));
        },
        [&](const rasm_rhino_uuid& item) {
            return picked([&](const CRhinoPickContext& held) {
                CRhinoObjRefArray hits;
                return object_of(document_of(reader.evaluation()), item).and_then([&](const CRhinoObject& object) { return object.Pick(held, hits) > 0 ? std::optional{0.0} : std::nullopt; });
            });
        },
        [&](const auto&) { return picked(traced); },
    });
}

auto snap(const Reader& reader, std::uint32_t primitive, const CRhinoObject& object, const CRhinoSnapContext& context, CRhinoSnapEvent& event) -> bool {
    const Primitive_cache& built = reader.cache(primitive);
    const ON_Xform& placed = reader.placement().sized;
    const auto traced = [&] { return std::ranges::count_if(built.strokes, [&](const Stroke& stroke) { return snap_curve(object, context, *stroke.curve, placed, event); }) != 0; };
    return reader.rows().primitives[primitive].shape.visit(Overloaded{
        [&](const rasm_rhino_shape& shape) { return RhCheckObjectSnapPoints(snaps_of(shape), context, event, placed * std::bit_cast<ON_Xform>(shape.unit)); },
        [&](const rasm_rhino_place& point) { return snap_point(object, context, placed * place_of(reader, point), event); },
        [&](const rasm_rhino_geometry_primitive&) {
            const bool edged = built.form && std::ranges::count_if(built.form->m_E, [&](const ON_BrepEdge& edge) { return snap_curve(object, context, edge, placed, event); }) != 0;
            return traced() || edged;
        },
        [&](const rasm_rhino_sector&) { return traced(); },
        [&](const rasm_rhino_path&) { return traced(); },
        [&](const rasm_rhino_ruler&) { return traced(); },
        [](const auto&) { return false; },
    });
}

}
