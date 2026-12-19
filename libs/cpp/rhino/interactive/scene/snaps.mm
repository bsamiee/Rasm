#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <functional>
#include <optional>
#include <ranges>
#include <utility>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/rulers.hpp"
#include "rhino/values/arguments.hpp"

namespace rhino::interactive::scene {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

static_assert(std::cmp_equal(std::to_underlying(rhino_snap_curve_extent_segment), std::to_underlying(CRhinoInferredCurve::csSegment))
              && std::cmp_equal(std::to_underlying(rhino_snap_curve_extent_infinite), std::to_underlying(CRhinoInferredCurve::csInfinite))
              && std::cmp_equal(std::to_underlying(rhino_snap_curve_extent_ray), std::to_underlying(CRhinoInferredCurve::csRay)));

// --- [OPERATIONS] ----------------------------------------------------------------------

auto snap_all(std::ranges::input_range auto&& items, auto submit) -> bool {
    bool changed = false;
    std::ranges::for_each(std::forward<decltype(items)>(items), [&](const auto& item) { changed = submit(item) || changed; });
    return changed;
}

auto bezier_spans(const ON_NurbsCurve& curve) { return std::views::indices(std::max(curve.CVCount() - curve.Degree(), 0)); }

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
    const bool intersects = world.m_bIntSnapCheck && (local.m_snap_mode & CRhinoAppSettings::os_intersection) != 0U;
    const auto candidate_of = [&](int span) {
        ON_BezierCurve bezier;
        double parameter = 0.0;
        const auto near = [&] {
            const ON_3dPoint placed = local.m_object_to_world * bezier.PointAt(parameter);
            CRhinoIntSnapCandidate candidate;
            candidate.m_bez = bezier;
            candidate.m_b2w = local.m_object_to_world;
            candidate.m_near_snap_xform = local.m_near_snap_xform;
            candidate.m_event = snap_event_at(object, world, placed, CRhinoAppSettings::os_near);
            candidate.m_event.m_near_t = parameter;
            candidate.m_event.m_snap_t = parameter;
            candidate.m_tanline = ON_Line{placed, placed + candidate.m_b2w * bezier.TangentAt(parameter)};
            candidate.m_bCheckVisibility = local.m_bCheckVisibility;
            return candidate;
        };
        return curve.ConvertSpanToBezier(span, bezier) && local.SnapToBBox(bezier.BoundingBox()) && local.NearSnapToBezier(bezier, &parameter, local.m_bCheckVisibility) ? std::optional{near()}
                                                                                                                                                                         : std::nullopt;
    };
    const int remaining = std::max(RhMaxIntSnapCandidateCount() - world.m_int_snap_candidates.Count(), 0);
    const auto spans = intersects && remaining > 0 ? bezier_spans(curve) : std::views::indices(0);
    std::ranges::for_each(spans | std::views::transform(candidate_of) | std::views::join | std::views::take(remaining),
        [&world](const CRhinoIntSnapCandidate& candidate) { const_cast<ON_ClassArray<CRhinoIntSnapCandidate>&>(world.m_int_snap_candidates).Append(candidate); });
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
    const bool strokes = snap_all(built.strokes, bounds);
    const bool edged = built.solid && snap_all(built.solid->edges, edges);
    return placed() || strokes || edged;
}

auto snap_copy(const Reader& reader, const CRhinoObject& object, const CRhinoSnapContext& context, CRhinoSnapEvent& event, std::uint32_t copy) -> bool {
    const ON_Xform placed = reader.placement().frame.sized * copy_of(reader.placement(), copy);
    const auto checked = [&](const CRhinoSnapContext& local) {
        CRhinoSnapEvent candidate;
        const auto nearby = [&](std::uint32_t primitive) { return local.SnapToBBox(bounds_of(reader, primitive)) && snap_primitive(reader, primitive, object, local, context, candidate); };
        const bool hit = snap_all(reader.rows().facts[reader.part()].primitives_on(copy), nearby);
        const auto updated = [&] {
            candidate.m_near_point = placed * candidate.m_near_point;
            candidate.m_snap___point = placed * candidate.m_snap___point;
            context.GetSnapDepth(candidate.m_near_point, &candidate.m_near_depth, &candidate.m_near_distance);
            context.GetSnapDepth(candidate.m_snap___point, &candidate.m_snap_depth, &candidate.m_snap_distance);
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

auto snap_curve(const Reader& reader, const rhino_snap_curve& row, const CRhinoObject& object, const CRhinoSnapContext& context, CRhinoSnapEvent& event) -> bool {
    const int inference = static_cast<int>(std::to_underlying(row.inference));
    const bool inferring = row.inference != rhino_inference_flags_none;
    const auto enabled = [&row](rhino_snap_curve_flags flag) { return magic_enum::enum_flags_test(row.flags, flag); };
    const auto submit = [&](CRhinoSnapEvent& hit) {
        hit.m_objref.SetSelectionPoint(hit.m_snap___point);
        hit.m_bInferred = inferring;
        hit.m_type = inference;
        return event.CompareAndUpdate(hit);
    };
    const auto direct = [&](const ON_BezierCurve& guide) {
        double closest = 0.0;
        const bool near = context.NearSnapToBezier(guide, &closest, context.m_bCheckVisibility);
        const double seed = near ? closest : ON_Interval::ZeroToOne.Mid();
        const auto found = [&](CRhinoAppSettings::osnap_mode mode, double parameter) {
            CRhinoSnapEvent hit = snap_event_at(object, context, guide.PointAt(parameter), mode);
            hit.m_snap_t = parameter;
            hit.m_near_t = near ? closest : parameter;
            hit.m_near_point = guide.PointAt(hit.m_near_t);
            context.GetSnapDepth(hit.m_near_point, &hit.m_near_depth, &hit.m_near_distance);
            return submit(hit);
        };
        const auto locate = [&](rhino_snap_curve_flags flag, CRhinoAppSettings::osnap_mode mode, auto solve, const auto& reference) {
            double parameter = 0.0;
            return enabled(flag) && std::invoke(solve, context, guide, reference, seed, &parameter) && found(mode, parameter);
        };
        const std::array updated{
            enabled(rhino_snap_curve_flags_near) && near && found(CRhinoAppSettings::os_near, closest),
            locate(rhino_snap_curve_flags_tangent, CRhinoAppSettings::os_tangent, &CRhinoSnapContext::TanSnapToBezier, context.m_basepoint),
            locate(rhino_snap_curve_flags_perpendicular, CRhinoAppSettings::os_perpendicular, &CRhinoSnapContext::PerpSnapToBezier, context.m_basepoint),
            locate(rhino_snap_curve_flags_quadrant, CRhinoAppSettings::os_quadrant, &CRhinoSnapContext::QuadSnapToBezier, context.m_cplane)
        };
        return std::ranges::contains(updated, true);
    };
    const auto inferred = [&](CRhinoInferredCurve& guide, CRhinoInferredCurve::eCurveStyle style, bool first, bool last) {
        const bool backward = first && !last && style == CRhinoInferredCurve::csInfinite && guide.Reverse();
        guide.m_style = first && last ? style : backward || (last && style != CRhinoInferredCurve::csSegment) ? CRhinoInferredCurve::csRay : CRhinoInferredCurve::csSegment;
        guide.m_type = inference;
        guide.m_bActive = enabled(rhino_snap_curve_flags_drawn);
        CRhinoSnapEvent hit;
        hit.m_snap_mode = guide.SnapTo(context, hit);
        hit.m_objref = CRhinoObjRef{&object};
        return hit.m_snap_mode != CRhinoAppSettings::os_none && (inferring || hit.m_snap_mode == CRhinoAppSettings::os_near) && submit(hit);
    };
    const auto snap_track = [&](const Track& track) {
        ON_NurbsCurve curve;
        const auto style = track.closed ? CRhinoInferredCurve::csSegment : static_cast<CRhinoInferredCurve::eCurveStyle>(row.extent);
        const auto snapped = [&](int span) {
            CRhinoInferredCurve guide;
            const bool converted = curve.ConvertSpanToBezier(span, guide);
            const bool hit = converted && direct(guide);
            const int knot = span + curve.Degree();
            const bool first = identical(curve.Knot(knot - 1), curve.Domain().Min());
            const bool last = identical(curve.Knot(knot), curve.Domain().Max());
            const bool extends = enabled(rhino_snap_curve_flags_near) && ((first && style == CRhinoInferredCurve::csInfinite) || (last && style != CRhinoInferredCurve::csSegment));
            const bool guided = converted && (inferring || extends) && inferred(guide, style, first, last);
            return hit || guided;
        };
        return track.curve->GetNurbForm(curve) != 0 && curve.ChangeDimension(3) && curve.Transform(reader.placement().frame.sized) && snap_all(bezier_spans(curve), snapped);
    };
    return track_of(reader, row.rail).transform(snap_track).value_or(false);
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
            const bool parts = snap_all(selected(list, evaluation, selection),
                [&](const Reader& reader) { return snap_all(std::views::indices(reader.placement().copies), [&](std::uint32_t copy) { return snap_copy(reader, object, context, event, copy); }); });
            const auto held = list.interaction.held();
            const bool curves = snap_all(drag_slice(rows, held, rows.snap_curves, &rhino_drag::snap_curves),
                [&](const rhino_snap_curve& row) { return snap_curve(Reader{list, evaluation, *held}, row, object, context, event); });
            return parts || curves;
        })
        .value_or(false);
}

}
