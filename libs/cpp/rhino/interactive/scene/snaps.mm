#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/rulers.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/identities.h"

namespace rhino::interactive::scene {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Curve_snap {
    rhino_snap_curve_flags flag;
    CRhinoAppSettings::osnap_mode mode;
    auto (*found)(const CRhinoSnapContext& context, const ON_BezierCurve& bezier, double seed, double& parameter) -> bool;
};

struct Extent_row {
    rhino_snap_curve_extent extent;
    CRhinoInferredCurve::eCurveStyle style;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PRIMITIVES]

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
    const bool intersects = world.m_bIntSnapCheck && (local.m_snap_mode & CRhinoAppSettings::os_intersection) != 0U;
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
        return reader.rows().primitives[primitive].shape.visit(values::Overloaded{
            [&](const rhino_place& point) {
                const ON_3dPoint at = place_of(reader, point);
                return (local.m_snap_mode & CRhinoAppSettings::os_point) != 0U && local.SnapToPoint(at, local.m_bCheckVisibility)
                       && event.CompareAndUpdate(snap_event_at(object, local, at, CRhinoAppSettings::os_point));
            },
            [&](const rhino_shape& shape) {
                CRhinoSnapEvent candidate;
                candidate.m_objref = CRhinoObjRef{&object};
                return RhCheckObjectSnapPoints(snaps_of(shape), local, candidate, std::bit_cast<ON_Xform>(shape.unit)) && event.CompareAndUpdate(candidate);
            },
            [](const values::One_of<rhino_geometry_primitive, rhino_sector, rhino_path, rhino_ruler, rhino_label, rhino_image, rhino_uuid, rhino_field, rhino_burst, rhino_inset> auto&) static {
                return false;
            }
        });
    };
    const bool strokes = std::ranges::count_if(built.strokes, bounds) != 0;
    const bool edged = built.solid && std::ranges::count_if(built.solid->edges, edges) != 0;
    return placed() || strokes || edged;
}

auto snap_copy(const Reader& reader, const CRhinoObject& object, const CRhinoSnapContext& context, CRhinoSnapEvent& event, std::uint32_t copy) -> bool {
    const ON_Xform placed = reader.placement().frame.sized * copy_of(reader.placement(), copy);
    const auto checked = [&](const CRhinoSnapContext& local) {
        CRhinoSnapEvent candidate;
        const auto nearby = [&](std::uint32_t primitive) { return local.SnapToBBox(bounds_of(reader, primitive)) && snap_primitive(reader, primitive, object, local, context, candidate); };
        const bool hit = std::ranges::count_if(reader.rows().facts[reader.part()].primitives_on(copy), nearby) != 0;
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

// --- [CURVES]

constexpr std::array curve_snaps{
    Curve_snap{
        .flag = rhino_snap_curve_flags_near,
        .mode = CRhinoAppSettings::os_near,
        .found =
            [](const CRhinoSnapContext& context, const ON_BezierCurve& bezier, double, double& parameter) static { return context.NearSnapToBezier(bezier, &parameter, context.m_bCheckVisibility); }
    },
    Curve_snap{
        .flag = rhino_snap_curve_flags_tangent,
        .mode = CRhinoAppSettings::os_tangent,
        .found =
            [](const CRhinoSnapContext& context, const ON_BezierCurve& bezier, double seed, double& parameter) static { return context.TanSnapToBezier(bezier, context.m_basepoint, seed, &parameter); }
    },
    Curve_snap{
        .flag = rhino_snap_curve_flags_perpendicular,
        .mode = CRhinoAppSettings::os_perpendicular,
        .found =
            [](const CRhinoSnapContext& context, const ON_BezierCurve& bezier, double seed, double& parameter) static {
                return context.PerpSnapToBezier(bezier, context.m_basepoint, seed, &parameter);
            }
    },
    Curve_snap{
        .flag = rhino_snap_curve_flags_quadrant,
        .mode = CRhinoAppSettings::os_quadrant,
        .found = [](const CRhinoSnapContext& context, const ON_BezierCurve& bezier, double seed, double& parameter) static {
            return context.QuadSnapToBezier(bezier, context.m_cplane, seed, &parameter);
        }
    }
};

constexpr std::array extents{
    Extent_row{.extent = rhino_snap_curve_extent_segment, .style = CRhinoInferredCurve::csSegment},
    Extent_row{.extent = rhino_snap_curve_extent_infinite, .style = CRhinoInferredCurve::csInfinite},
    Extent_row{.extent = rhino_snap_curve_extent_ray, .style = CRhinoInferredCurve::csRay}
};
static_assert(indexed(extents, &Extent_row::extent));

auto beziers_of(const ON_Curve& curve, const ON_Xform& placed) -> std::vector<ON_BezierCurve> {
    ON_NurbsCurve nurbs;
    const int spans = curve.GetNurbForm(nurbs) != 0 ? std::max(nurbs.CVCount() - nurbs.Order() + 1, 0) : 0;
    return std::views::indices(spans)
           | std::views::transform([&](int span) {
                 ON_BezierCurve bezier;
                 return nurbs.ConvertSpanToBezier(span, bezier) && bezier.Transform(placed) ? std::optional{bezier} : std::nullopt;
             })
           | std::views::join
           | std::ranges::to<std::vector>();
}

auto snap_curve(const Reader& reader, const rhino_snap_curve& row, const CRhinoObject& object, const CRhinoSnapContext& context, CRhinoSnapEvent& event) -> bool {
    const auto inference = static_cast<int>(std::to_underlying(row.inference));
    const bool inferring = row.inference != rhino_inference_flags_none;
    const auto updates = [&](CRhinoSnapEvent hit) {
        hit.m_bInferred = inferring;
        hit.m_type = inference;
        return event.CompareAndUpdate(hit);
    };
    const auto located = [&](const ON_BezierCurve& bezier, const Curve_snap& member) -> std::optional<CRhinoSnapEvent> {
        double parameter = ON_Interval::ZeroToOne.Mid();
        const auto hit = [&] {
            CRhinoSnapEvent found = snap_event_at(object, context, bezier.PointAt(parameter), member.mode);
            found.m_near_t = parameter;
            found.m_snap_t = parameter;
            return found;
        };
        return magic_enum::enum_flags_test(row.flags, member.flag) && member.found(context, bezier, parameter, parameter) ? std::optional{hit()} : std::nullopt;
    };
    const std::vector<ON_BezierCurve> beziers =
        track_of(reader, row.rail).transform([&reader](const Track& track) { return beziers_of(*track.curve, reader.placement().frame.sized); }).value_or(std::vector<ON_BezierCurve>{});
    const auto inferred = [&](const ON_BezierCurve& bezier, std::size_t span) -> std::optional<CRhinoSnapEvent> {
        const CRhinoInferredCurve::eCurveStyle style = extents[std::to_underlying(row.extent)].style;
        const bool joined = beziers.size() > 1U;
        CRhinoInferredCurve guide;
        guide.ON_BezierCurve::operator=(bezier);
        const bool backward = joined && span == 0U && style == CRhinoInferredCurve::csInfinite && guide.Reverse();
        const bool forward = joined && span + 1U == beziers.size() && style != CRhinoInferredCurve::csSegment;
        guide.m_style = !joined ? style : backward || forward ? CRhinoInferredCurve::csRay : CRhinoInferredCurve::csSegment;
        guide.m_type = inference;
        guide.m_bActive = magic_enum::enum_flags_test(row.flags, rhino_snap_curve_flags_drawn);
        CRhinoSnapEvent found;
        found.m_snap_mode = guide.SnapTo(context, found);
        found.m_objref = CRhinoObjRef{&object};
        return found.m_snap_mode == CRhinoAppSettings::os_none ? std::nullopt : std::optional{found};
    };
    const auto snapped = [&](const auto& entry) {
        const auto& [span, bezier] = entry;
        auto members = curve_snaps | std::views::transform([&](const Curve_snap& member) { return located(bezier, member); }) | std::views::join;
        const bool direct = std::ranges::count_if(members, updates) != 0;
        const bool indirect = std::ranges::count_if(inferring ? inferred(bezier, static_cast<std::size_t>(span)) : std::nullopt, updates) != 0;
        return direct || indirect;
    };
    return std::ranges::count_if(std::views::enumerate(beziers), snapped) != 0;
}

}

// --- [PARTS]

auto snap(List& list, const CRhinoObject& object, const CRhinoSnapContext& context, CRhinoSnapEvent& event, const Selection& selection, Clock::time_point now) -> bool {
    const auto viewport = values::borrowed<const CRhinoViewport>(CRhinoViewport::FromViewportId(context.m_snap_viewport_id)).or_else([&] {
        return values::borrowed<const CRhinoViewport>(context.m_view == nullptr ? nullptr : &context.m_view->ActiveViewport());
    });
    return viewport.and_then([&](const CRhinoViewport& active) { return shown_in(list, active, now); })
        .transform([&](Evaluation& evaluation) {
            const Rows& rows = *list.rows;
            const bool parts = std::ranges::count_if(selected(list, evaluation, selection), [&](const Reader& reader) {
                return std::ranges::count_if(std::views::indices(reader.placement().copies), [&](std::uint32_t copy) { return snap_copy(reader, object, context, event, copy); }) != 0;
            }) != 0;
            const auto held = list.interaction.held();
            const bool curves = std::ranges::count_if(drag_slice(rows, held, rows.snap_curves, &rhino_drag::snap_curves), [&](const rhino_snap_curve& row) {
                return snap_curve(Reader{list, evaluation, *held}, row, object, context, event);
            }) != 0;
            return parts || curves;
        })
        .value_or(false);
}

}
