#include "snaps.hpp"

#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <functional>
#include <optional>
#include <ranges>
#include <tuple>
#include <utility>

#include "bounds.hpp"
#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "primitives.hpp"
#include "rhino/arguments.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/identities.h"
#include "rhino/viewport/views.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/evaluations.hpp"
#include "rhino/widgets/lists/lists.hpp"
#include "rhino/widgets/lists/readers.hpp"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/lists/selections.hpp"
#include "rhino/widgets/motion/rails.hpp"
#include "rhino/widgets/styles/transitions.hpp"
#include "shapes.hpp"
#include "strokes.hpp"

using data::outcomes::borrowed;
using data::outcomes::Overloaded;

namespace rhino::widgets {

// --- [OPERATIONS] ----------------------------------------------------------------------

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
        [](const values::
                One_of<rhino_geometry_primitive, rhino_sector, rhino_path, rhino_ruler, rhino_label, rhino_image, rhino_uuid, rhino_field, rhino_burst, rhino_inset, Aperture_marker> auto&) static {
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
                    const auto published = evaluation.published;
                    const List_snapshot& snapshot = published ? *published : list.snapshot();
                    const bool parts = snap_all(selected(snapshot, evaluation, selection), [&](const Reader& reader) {
                        return snap_all(std::views::indices(reader.placement().copies), [&](std::uint32_t copy) { return snap_copy(reader, object, base, context, event, copy); });
                    });
                    const auto held = snapshot.interaction.held();
                    const Rows& rows = *snapshot.rows;
                    const bool curves = snap_all(drag_slice(rows, held, rows.snap_curves, &rhino_drag::snap_curves),
                        [&](const rhino_snap_curve& row) { return snap_curve(Reader{snapshot, evaluation, *held}, row, object, port, context, event); });
                    return parts || curves;
                });
            })
            .value_or(false);
    });
}

}
