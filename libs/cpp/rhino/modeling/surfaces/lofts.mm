#include "rhino/modeling/surfaces/lofts.h"

#include <boost/scope/scope_exit.hpp>

#include <algorithm>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <span>
#include <utility>
#include <vector>

#include "rhino/modeling/breps/edge_chains.h"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::modeling {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr values::Correspondence loft_kinds{
    values::Row{.encoded = rasm_rhino_loft_kind_normal, .decoded = CArgsRhinoLoftEx::LoftType::Normal},
    values::Row{.encoded = rasm_rhino_loft_kind_loose, .decoded = CArgsRhinoLoftEx::LoftType::Loose},
    values::Row{.encoded = rasm_rhino_loft_kind_tight, .decoded = CArgsRhinoLoftEx::LoftType::Tight},
    values::Row{.encoded = rasm_rhino_loft_kind_straight, .decoded = CArgsRhinoLoftEx::LoftType::Straight},
    values::Row{.encoded = rasm_rhino_loft_kind_uniform, .decoded = CArgsRhinoLoftEx::LoftType::Uniform}
};

constexpr values::Correspondence loft_conditions{
    values::Row{.encoded = rasm_rhino_loft_condition_tight, .decoded = CArgsRhinoLoftEx::LoftEnds::Tight},
    values::Row{.encoded = rasm_rhino_loft_condition_straight, .decoded = CArgsRhinoLoftEx::LoftEnds::Straight},
    values::Row{.encoded = rasm_rhino_loft_condition_loose, .decoded = CArgsRhinoLoftEx::LoftEnds::Loose},
    values::Row{.encoded = rasm_rhino_loft_condition_natural, .decoded = CArgsRhinoLoftEx::LoftEnds::Natural},
    values::Row{.encoded = rasm_rhino_loft_condition_tangent, .decoded = CArgsRhinoLoftEx::LoftEnds::Tangent}
};

constexpr values::Correspondence loft_simplifications{
    values::Row{.encoded = rasm_rhino_loft_simplification_none, .decoded = CArgsRhinoLoftEx::LoftSimplify::None},
    values::Row{.encoded = rasm_rhino_loft_simplification_rebuild, .decoded = CArgsRhinoLoftEx::LoftSimplify::Rebuild},
    values::Row{.encoded = rasm_rhino_loft_simplification_refit, .decoded = CArgsRhinoLoftEx::LoftSimplify::Refit}
};

constexpr values::Correspondence tangent_directions{
    values::Row{.encoded = rasm_rhino_tangent_direction_automatic, .decoded = CArgsRhinoLoftEx::TangentDirection::Automatic},
    values::Row{.encoded = rasm_rhino_tangent_direction_isocurve, .decoded = CArgsRhinoLoftEx::TangentDirection::Isocurve},
    values::Row{.encoded = rasm_rhino_tangent_direction_perpendicular, .decoded = CArgsRhinoLoftEx::TangentDirection::Perpendicular}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto loft_curve_of(const rasm_rhino_loft_section& section) -> std::expected<std::unique_ptr<CRhinoLoftCurve>, values::Rhino_error> {
    return values::build_from(
        [&](const ON_Curve& curve, std::optional<std::reference_wrapper<ON_BrepTrim>> trim, std::optional<ON_Plane> plane) {
            const auto seam = ON_IsValid(section.seam) ? std::optional{section.seam} : std::nullopt;
            auto held = std::make_unique<CRhinoLoftCurve>();
            held->m_curve = curve.DuplicateCurve();
            held->m_trim = trim ? &trim->get() : nullptr;
            held->m_pick_t = seam.value_or(held->m_pick_t);
            held->m_pick_point = seam.transform([&](double at) { return curve.PointAt(at); }).value_or(held->m_pick_point);
            held->m_plane = plane.value_or(held->m_plane);
            held->m_bClosed = curve.IsClosed();
            held->m_bPlanar = plane.has_value() || curve.IsPlanar(&held->m_plane);
            held->m_bRev = section.reversed;
            return held;
        },
        values::as<ON_Curve>(section.curve),
        values::decode_optional(values::borrowed(static_cast<const ON_Object*>(section.brep)),
            [&](const ON_Object& host) {
                return values::as<ON_Brep>(host).and_then([&](const ON_Brep& brep) { return values::present(brep.Trim(section.trim), values::Rhino_error::out_of_range); });
            }),
        values::decode_optional(section.planar ? std::optional<const rasm_rhino_plane&>{section.plane} : std::nullopt, values::plane_of));
}

auto arguments_of(const rasm_rhino_loft& loft) -> std::expected<CArgsRhinoLoftEx, values::Rhino_error> {
    CArgsRhinoLoftEx arguments;
    const auto set_end = [&](const rasm_rhino_loft_end& end, auto condition, auto direction, auto match, auto use, auto point) {
        return values::build_from(
            [&](CArgsRhinoLoftEx::LoftEnds decoded, CArgsRhinoLoftEx::TangentDirection tangent, std::optional<ON_3dPoint> through) {
                std::invoke(condition, arguments, decoded);
                std::invoke(direction, arguments, tangent);
                std::invoke(match, arguments, end.matches_tangent);
                std::invoke(use, arguments, static_cast<int>(end.has_point));
                std::ranges::for_each(through, [&](const ON_3dPoint& at) { std::invoke(point, arguments, at); });
            },
            loft_conditions.decode(end.condition),
            tangent_directions.decode(end.direction),
            values::decode_optional(end.has_point ? std::optional<const rasm_rhino_point&>{end.point} : std::nullopt, values::point_of));
    };
    return values::build_from(
        [&](double tolerance, double angle_tolerance, double refit_tolerance, enum CArgsRhinoLoftEx::LoftType kind, CArgsRhinoLoftEx::LoftSimplify simplification) {
            arguments.SetTolerance(tolerance);
            arguments.SetAngleToleranceRadians(angle_tolerance);
            arguments.SetRefitTolerance(refit_tolerance);
            arguments.SetRebuildPointCount(loft.rebuild_points);
            arguments.SetLoftType(kind);
            arguments.SetSimplifyMethod(simplification);
            arguments.SetClosed(loft.closed);
            arguments.SetSolid(loft.solid);
            arguments.SetSplitAtTangents(loft.splits_at_tangents);
        },
        values::positive(loft.tolerance),
        values::positive(loft.angle_tolerance),
        values::positive(loft.refit_tolerance),
        loft_kinds.decode(loft.kind),
        loft_simplifications.decode(loft.simplification))
        .and_then([&] {
            return set_end(loft.start,
                &CArgsRhinoLoftEx::SetStartCondition,
                &CArgsRhinoLoftEx::SetStartTangentDirection,
                &CArgsRhinoLoftEx::SetMatchStartTangent,
                &CArgsRhinoLoftEx::SetUseStartPoint,
                &CArgsRhinoLoftEx::SetStartPoint);
        })
        .and_then([&] {
            return set_end(loft.end,
                &CArgsRhinoLoftEx::SetEndCondition,
                &CArgsRhinoLoftEx::SetEndTangentDirection,
                &CArgsRhinoLoftEx::SetMatchEndTangent,
                &CArgsRhinoLoftEx::SetUseEndPoint,
                &CArgsRhinoLoftEx::SetEndPoint);
        })
        .transform([&] { return arguments; });
}

auto make_loft(std::span<const rasm_rhino_loft_section> sections, CArgsRhinoLoftEx arguments, ON_SimpleArray<ON_Geometry*>& geometries) -> std::expected<void, values::Rhino_error> {
    ON_SimpleArray<ON_Geometry*> made;
    auto discard = boost::scope::scope_exit{[&] { std::ranges::for_each(made, [](ON_Geometry* geometry) { const std::unique_ptr<ON_Geometry> released{geometry}; }); }};
    return values::require(sections.size() >= 2U, values::Rhino_error::out_of_range)
        .and_then([&] { return values::traverse(sections, loft_curve_of); })
        .and_then([&](const std::vector<std::unique_ptr<CRhinoLoftCurve>>& curves) {
            ON_SimpleArray<const CRhinoLoftCurve*> inputs;
            std::ranges::for_each(curves, [&](const std::unique_ptr<CRhinoLoftCurve>& curve) { inputs.Append(curve.get()); });
            arguments.SetAllowStartTangent(curves.front()->m_trim != nullptr);
            arguments.SetAllowEndTangent(curves.back()->m_trim != nullptr);
            return values::require(RhinoSdkLoftEx(arguments, inputs, made) && made.Count() > 0, values::Rhino_error::declined);
        })
        .transform([&] {
            geometries = std::move(made);
            discard.set_active(false);
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_loft_create(const rasm_rhino_loft* loft, const rasm_rhino_loft_section* sections, size_t count, void* geometries) noexcept {
    return values::boundary(
        [sections, count](const rasm_rhino_loft& stated, ON_SimpleArray<ON_Geometry*>& made) {
            return values::build_from([&](std::span<const rasm_rhino_loft_section> rows, const CArgsRhinoLoftEx& arguments) { return make_loft(rows, arguments, made); },
                values::elements_of(sections, count),
                arguments_of(stated));
        },
        values::borrowed(loft),
        values::borrowed(static_cast<ON_SimpleArray<ON_Geometry*>*>(geometries)));
}

}
